import SwiftUI

enum BugReportScreen {
    case dictionary, study, studyQuestion(Int), exams, settings, unavailable

    var code: String {
        switch self {
        case .dictionary: "dictionary"
        case .study: "study"
        case .studyQuestion(let number): "study-question:\(number)"
        case .exams: "exams"
        case .settings: "settings"
        case .unavailable: "unavailable"
        }
    }

    var receiptLabel: String {
        switch self {
        case .dictionary: "字典"
        case .study: "學習"
        case .studyQuestion(let number): "練習第 \(number) 題"
        case .exams: "考試"
        case .settings: "設定"
        case .unavailable: "其他畫面"
        }
    }
}

struct BugReportDevice {
    let appVersion: String
    let appBuild: String
    let osVersion: String
    let deviceModel: String

    @MainActor static var current: Self {
        #if targetEnvironment(simulator)
        let model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? "Simulator"
        #else
        var info = utsname()
        uname(&info)
        let model = withUnsafeBytes(of: &info.machine) { bytes in
            String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        #endif
        return Self(
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
            appBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            osVersion: UIDevice.current.systemVersion,
            deviceModel: model.wholeMatch(of: #/(?:iPhone|iPad|iPod)\d{1,3},\d{1,3}/#) != nil ? model :
                (UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone")
        )
    }
}

enum BugReport {
    static let screenshotLimit = 256 * 1024
    static let bodyLimit = 4 * ((screenshotLimit + 2) / 3) + 8192
    static let descriptionLimit = 300
    static let endpoint = ReportPost.endpoint?.deletingLastPathComponent().appending(path: "bug-reports")

    @MainActor static func capture(_ window: UIWindow) -> Data? {
        let size = window.bounds.size
        guard size.width > 0, size.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        format.scale = min(window.traitCollection.displayScale, 1280 / max(size.width, size.height))
        var captured = false
        let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            captured = window.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: false)
        }
        guard captured else { return nil }
        for quality in [0.72, 0.50, 0.28, 0.12] {
            if let jpeg = image.jpegData(compressionQuality: quality), jpeg.count <= screenshotLimit { return jpeg }
        }
        return nil
    }
}

extension ReportPost {
    init?(bug screen: BugReportScreen, device: BugReportDevice, description: String, screenshot: Data?, retry: ReportPost? = nil) {
        let trimmed = description.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= BugReport.descriptionLimit,
              (screenshot?.count ?? 0) <= BugReport.screenshotLimit else { return nil }
        var fields = [
            "kind": "bug", "description": trimmed, "appVersion": device.appVersion, "appBuild": device.appBuild,
            "osVersion": device.osVersion, "deviceModel": device.deviceModel, "screen": screen.code,
        ]
        fields["screenshotJPEG"] = screenshot?.base64EncodedString()
        self.init(fields: fields, limit: BugReport.bodyLimit, retry: retry)
    }
}

extension EnvironmentValues {
    @Entry var showingShakeReport = false
}

struct ShakeBugReporting: ViewModifier {
    let screen: BugReportScreen
    var presentingOtherSheet = false
    @State private var draft: Draft?

    private struct Draft: Identifiable {
        let id = UUID()
        let screen: BugReportScreen
        let screenshot: Data?
    }

    func body(content: Content) -> some View {
        content
            .environment(\.showingShakeReport, draft != nil)
            .background {
                ShakeListener { window in
                    guard draft == nil, !presentingOtherSheet else { return }
                    draft = Draft(screen: screen, screenshot: BugReport.capture(window))
                }
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
            }
            .sheet(item: $draft) { draft in
                BugReportView(screen: draft.screen, screenshot: draft.screenshot)
            }
    }
}

private struct ShakeListener: UIViewRepresentable {
    let onShake: (UIWindow) -> Void

    func makeUIView(context: Context) -> Responder { Responder() }

    func updateUIView(_ view: Responder, context: Context) { view.onShake = onShake }

    final class Responder: UIView {
        var onShake: ((UIWindow) -> Void)?
        private var keyboardVisible = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            let notifications = NotificationCenter.default
            notifications.addObserver(self, selector: #selector(keyboardWillShow), name: UIResponder.keyboardWillShowNotification, object: nil)
            notifications.addObserver(self, selector: #selector(keyboardDidHide), name: UIResponder.keyboardDidHideNotification, object: nil)
            notifications.addObserver(self, selector: #selector(textDidEnd), name: UITextField.textDidEndEditingNotification, object: nil)
            notifications.addObserver(self, selector: #selector(textDidEnd), name: UITextView.textDidEndEditingNotification, object: nil)
            notifications.addObserver(self, selector: #selector(claimIfIdle), name: UIWindow.didBecomeKeyNotification, object: nil)
        }

        required init?(coder: NSCoder) { nil }

        override var canBecomeFirstResponder: Bool { true }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            claimIfIdle()
        }

        override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
            guard motion == .motionShake, let window, window.isKeyWindow,
                  window.windowScene?.activationState == .foregroundActive,
                  window.rootViewController?.presentedViewController == nil,
                  !keyboardVisible, !Self.hasTextFocus(in: window) else {
                super.motionEnded(motion, with: event)
                return
            }
            onShake?(window)
        }

        @objc private func keyboardWillShow() { keyboardVisible = true }

        @objc private func keyboardDidHide() {
            keyboardVisible = false
            claimIfIdle()
        }

        @objc private func textDidEnd() {
            // The editor gives up first responder after its end-editing notification.
            Task { @MainActor [weak self] in self?.claimIfIdle() }
        }

        @objc private func claimIfIdle() {
            guard let window, window.isKeyWindow, !keyboardVisible, !isFirstResponder,
                  !Self.hasTextFocus(in: window) else { return }
            // A sheet's keyboard can finish hiding while the sheet is still on screen.
            // Only presentation is gated on the absence of a sheet.
            becomeFirstResponder()
        }

        private static func hasTextFocus(in view: UIView) -> Bool {
            if view.isFirstResponder && view is any UIKeyInput { return true }
            return view.subviews.contains { hasTextFocus(in: $0) }
        }
    }
}

struct BugReportView: View {
    let screen: BugReportScreen
    @State var screenshot: Data? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.reportTransport) private var transport
    @Environment(MissingReports.self) private var reports
    @FocusState private var descriptionFocused: Bool
    @State private var description = ""
    @State private var lastPost: ReportPost?
    @State private var sending: Task<Void, Never>?
    @State private var result: ReportResult?
    @State private var sharing = false
    private let device = BugReportDevice.current

    private var ready: Bool {
        !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && description.count <= BugReport.descriptionLimit
    }

    private var privacySummary: String {
        let data = screenshot == nil ? "說明、版本、機型與畫面類別" : "說明、版本、機型、畫面類別與截圖"
        switch BugReport.endpoint?.scheme {
        case "http": return "按「送出」才將\(data)送到本機測試服務。"
        case "https": return "按「送出」才將\(data)送給 Lexvane 開發者，保存 90 天。"
        default: return "按「送出」才開啟分享；由你決定是否分享\(data)。"
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("請描述遇到的問題", text: $description, axis: .vertical)
                        .lineLimit(3...8)
                        .focused($descriptionFocused)
                        .accessibilityIdentifier("bug-report-description")
                } footer: {
                    if description.count > BugReport.descriptionLimit {
                        Text("說明過長，請刪減 \(description.count - BugReport.descriptionLimit) 字。")
                            .foregroundStyle(.red)
                    }
                }
                .disabled(sending != nil)

                if let screenshot, let thumbnail = UIImage(data: screenshot) {
                    Section("螢幕截圖") {
                        HStack(alignment: .top) {
                            Image(uiImage: thumbnail)
                                .resizable().scaledToFit().frame(maxHeight: 230)
                                .clipShape(.rect(cornerRadius: 8))
                                .accessibilityLabel("回報前的 App 畫面")
                            Spacer()
                            Button("移除截圖", systemImage: "xmark.circle") { self.screenshot = nil }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.borderless)
                                .frame(minWidth: 44, minHeight: 44)
                        }
                    }
                    .disabled(sending != nil)
                }

                Section {
                    if let message = result?.failureMessage {
                        Text(message)
                        Button("分享回報", systemImage: "square.and.arrow.up") {
                            descriptionFocused = false
                            sharing = true
                        }
                        .disabled(!ready)
                    }
                    Button(sending != nil ? "送出中…" : result == nil ? "送出" : "重新送出", action: send)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .frame(maxWidth: .infinity)
                        .disabled(!ready || sending != nil)
                } footer: {
                    ReportPrivacyNotice(summary: privacySummary)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("回報問題")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .disabled(sending != nil)
                }
            }
        }
        .sheet(isPresented: $sharing) {
            let text = """
                Lexvane｜問題回報
                \(description.trimmingCharacters(in: .whitespacesAndNewlines))
                App：\(device.appVersion)（\(device.appBuild)）
                iOS：\(device.osVersion) · \(device.deviceModel)
                畫面：\(screen.code)
                """
            BugReportShare(text: text, screenshot: screenshot)
        }
        .interactiveDismissDisabled(sending != nil)
        .onDisappear { sending?.cancel() }
    }

    private func send() {
        guard sending == nil, ready else { return }
        descriptionFocused = false
        guard let endpoint = BugReport.endpoint else {
            sharing = true
            return
        }
        guard let post = ReportPost(bug: screen, device: device, description: description,
                                    screenshot: screenshot, retry: lastPost) else {
            result = .invalid
            return
        }
        lastPost = post
        result = nil
        sending = Task {
            let delivered = await reports.send(post, to: endpoint, kind: .bug, label: screen.receiptLabel, transport: transport)
            guard !Task.isCancelled else { return }
            if delivered == .received {
                dismissReceivedReport(dismiss)
            } else {
                result = delivered
            }
            sending = nil
        }
    }
}

private struct BugReportShare: UIViewControllerRepresentable {
    let text: String
    let screenshot: Data?

    func makeUIViewController(context: Context) -> UIActivityViewController {
        var items: [Any] = [text]
        if let screenshot, let image = UIImage(data: screenshot) { items.append(image) }
        return UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
