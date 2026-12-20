import SwiftUI
import UniformTypeIdentifiers

struct DataSettings: View {
    let store: StudyStore
    let session: StudySession?
    let version: String
    let sources: [VocabularyPack.Source]
    let wordlist: VocabularyPack.Wordlist?
    let replaced: (StudySession) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var document: BackupDocument?
    @State private var exporting = false
    @State private var importing = false
    @State private var backup: StudyBackup?
    @State private var deleting = false
    @State private var clearingHistory = false
    @State private var confirmingDeletion = false
    @State private var busy = false
    @State private var message: String?
    @State private var reportingBug = false

    var body: some View {
        NavigationStack {
            Form {
                backupSection
                if let session {
                    Section {
                        Button("清除查詢紀錄", systemImage: "clock.arrow.circlepath", role: .destructive) {
                            clearingHistory = true
                        }
                        .disabled(!session.hasLookupHistory)
                    } footer: {
                        Text(session.hasLookupHistory ? "保留作答、學習進度、考試與時間設定。" : "目前沒有查詢紀錄。")
                    }
                    .alert("清除查詢紀錄？", isPresented: $clearingHistory) {
                        Button("清除", role: .destructive) {
                            perform {
                                replaced(try session.clearingLookupHistory())
                                message = "已清除這台裝置上的查詢紀錄。"
                            }
                        }
                        Button("取消", role: .cancel) {}
                    } message: {
                        Text("將刪除最近查詢、暫不推薦與待診斷的查詢紀錄。已看過答案的題目仍依原規則評分。已匯出的備份不受影響。")
                    }
                }
                deletionSection
                Section("關於 Lexvane") {
                    Button("回報問題", systemImage: "ladybug") { reportingBug = true }
                    NavigationLink("隱私與資料") { PrivacyView() }
                    if let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                        LabeledContent("App 版本", value: appVersion)
                    }
                    LabeledContent("詞庫版本", value: version)
                    if sources.isEmpty {
                        Text("範例詞庫 · 未審核").foregroundStyle(.secondary)
                    } else {
                        NavigationLink("詞庫來源與授權") {
                            List {
                                if let wordlist {
                                    Section("\(wordlist.id) · \(wordlist.publisher)") {
                                        Text(wordlist.title)
                                        Text(wordlist.locator)
                                    }
                                }
                                ForEach(sources, id: \.id) { source in
                                    Section("\(source.id) · \(source.version)") {
                                        Text(source.attribution)
                                        Text(source.license)
                                    }
                                }
                            }
                            .navigationTitle("詞庫來源與授權")
                        }
                    }
                    NavigationLink("FSRS 授權") {
                        ScrollView {
                            if let url = Bundle.main.url(forResource: "FSRS-LICENSE", withExtension: "txt"),
                               let license = try? String(contentsOf: url, encoding: .utf8) {
                                Text(license).padding().textSelection(.enabled)
                            } else {
                                Text("無法讀取授權文件。")
                            }
                        }
                        .navigationTitle("FSRS 授權")
                    }
                }
            }
            .navigationTitle("設定")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .disabled(busy)
            .overlay {
                if busy {
                    ProgressView("處理中…").padding().background(.regularMaterial, in: .rect(cornerRadius: 16))
                }
            }
            .alert("學習資料", isPresented: presented($message), presenting: message) { _ in
                Button("好", role: .cancel) {}
            } message: { Text($0) }
        }
        .interactiveDismissDisabled(busy)
        .sheet(isPresented: $reportingBug) { BugReportView(screen: .settings) }
    }

    private var backupSection: some View {
        Section {
            if session != nil {
                Button("匯出備份", systemImage: "square.and.arrow.up", action: export)
            }
            Button("從備份還原", systemImage: "arrow.counterclockwise") { importing = true }
        } header: {
            Text("學習資料")
        } footer: {
            Text("備份包含查詢紀錄、學習進度、考試與時間設定。檔案未加密，上限為 256 MiB。請存放在安全的位置，只還原自己的備份。")
        }
        .fileExporter(isPresented: $exporting, document: document, contentType: .data, defaultFilename: filename) {
            switch $0 {
            case .success: message = "備份已儲存。"
            case .failure: message = "無法儲存備份。請確認儲存位置與剩餘空間。"
            }
        }
        .onChange(of: exporting) { if !exporting { document = nil } }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            perform {
                let url = try result.get()
                backup = try await Task.detached { try BackupDocument.read(url) }.value
            }
        }
        .alert("還原備份？", isPresented: presented($backup), presenting: backup) { selected in
            Button("取代並還原", role: .destructive) { replace(with: selected) }
            Button("取消", role: .cancel) {}
        } message: { selected in
            Text("備份含 \(selected.events.count) 筆紀錄。還原會取代這台裝置上的學習與查詢資料，無法復原。")
        }
    }

    private var filename: String {
        "Lexvane-\(ChineseDate.label(.now, includingYear: true)).lexvane"
    }

    private var deletionSection: some View {
        Section {
            Button("清除個人資料", systemImage: "trash", role: .destructive) { deleting = true }
        } footer: {
            Text("保留內建詞庫。已匯出的檔案及系統備份需另行管理。")
        }
        .confirmationDialog("清除這台裝置上的個人資料？", isPresented: $deleting, titleVisibility: .visible) {
            Button("繼續清除", role: .destructive) { confirmingDeletion = true }
            Button("取消", role: .cancel) {}
        }
        .alert("確定永久清除？", isPresented: $confirmingDeletion) {
            Button("永久清除", role: .destructive) { replace(with: nil) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("所有查詢紀錄、學習進度、考試與時間設定都會刪除。此操作無法復原。")
        }
    }

    private func presented<T>(_ value: Binding<T?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
    }

    private func export() {
        perform {
            let data = try await Task.detached { [store] in try store.export() }.value
            document = BackupDocument(data: data)
            exporting = true
        }
    }

    private func replace(with snapshot: StudyBackup?) {
        perform {
            let replacement = try await Self.prepare(store, snapshot)
            do {
                try store.install(replacement, replacing: session)
                message = snapshot == nil ? "已清除這台裝置上的個人資料。" : "已還原備份。"
            } catch BackupFailure.cleanup {
                message = "資料已切換，但未能完全移除舊檔。請重新開啟 App 完成清除。"
            }
            replaced(replacement)
        }
    }

    @concurrent private static func prepare(_ store: StudyStore, _ backup: StudyBackup?) async throws -> sending StudySession {
        try store.prepare(backup)
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do { try await operation() }
            catch {
                let reason = switch error as? BackupFailure {
                case .wrongFormat: "請選擇 Lexvane 匯出的備份檔。"
                case .newer: "備份版本較新。請更新 App 後再試。"
                case .damaged: "備份已損毀或不完整。請選擇其他備份。"
                case .incompatible: "備份與目前的 App 或詞庫不相容。"
                case .replay: "備份中的學習紀錄無法還原。請選擇其他備份。"
                case .tooLarge: "備份超過 256 MiB，無法處理。"
                default: "無法存取檔案。請確認檔案可用、裝置已解鎖且有足夠空間。"
                }
                message = "\(reason)原有資料未變更。"
            }
        }
    }
}

private struct BackupDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.data]
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw BackupFailure.wrongFormat }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        let wrapper = FileWrapper(regularFileWithContents: data)
        wrapper.fileAttributes[FileAttributeKey.protectionKey.rawValue] = FileProtectionType.complete
        return wrapper
    }

    static func read(_ url: URL) throws -> StudyBackup {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var error: NSError?
        var result: Result<StudyBackup, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, error: &error) { file in
            result = Result {
                let info = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                guard info.isRegularFile == true, let size = info.fileSize else { throw BackupFailure.wrongFormat }
                guard size <= StudyBackup.maximumSize else { throw BackupFailure.tooLarge }
                return try StudyBackup(data: Data(contentsOf: file))
            }
        }
        if let error { throw error }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        return try result.get()
    }
}
