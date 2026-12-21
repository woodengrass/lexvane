import Foundation
import ImageIO
import CryptoKit

guard CommandLine.arguments.count == 2 else {
    print("用法：xcrun swift tools/ReleaseCheck/main.swift <Lexvane.app>")
    exit(2)
}
let app = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
var failures = [String]()

func require(_ condition: Bool, _ message: String) {
    if !condition { failures.append(message) }
}

func resource(_ name: String) -> Data? {
    try? Data(contentsOf: app.appendingPathComponent(name), options: .mappedIfSafe)
}

func matchesSource(_ path: String) -> Bool {
    let source = URL(fileURLWithPath: path)
    guard let data = try? Data(contentsOf: source), !data.isEmpty else { return false }
    return resource(source.lastPathComponent) == data
}

typealias DictionaryValue = [String: Any]
func plist(_ name: String) -> DictionaryValue? {
    guard let data = resource(name) else { return nil }
    return try? PropertyListSerialization.propertyList(from: data, format: nil) as? DictionaryValue
}

func isFalse(_ value: Any?) -> Bool {
    guard let value = value as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
    return !value.boolValue
}

func validIcon(_ info: DictionaryValue) -> Bool {
    guard let icons = info["CFBundleIcons"] as? DictionaryValue,
          let primary = icons["CFBundlePrimaryIcon"] as? DictionaryValue,
          primary["CFBundleIconName"] as? String == "AppIcon",
          let names = primary["CFBundleIconFiles"] as? [String],
          let assets = resource("Assets.car"), !assets.isEmpty else { return false }
    return names.contains { name in
        guard let png = resource("\(name)@2x.png"),
              let source = CGImageSourceCreateWithData(png as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return false }
        return image.width == 120 && image.height == 120
    }
}

func validPrivacyManifest() -> Bool {
    guard let manifest = plist("PrivacyInfo.xcprivacy"),
          isFalse(manifest["NSPrivacyTracking"]),
          manifest["NSPrivacyTrackingDomains"] == nil || manifest["NSPrivacyTrackingDomains"] as? [String] == [],
          let accessed = manifest["NSPrivacyAccessedAPITypes"] as? [DictionaryValue],
          let collected = manifest["NSPrivacyCollectedDataTypes"] as? [DictionaryValue] else { return false }
    for api in accessed {
        guard let category = api["NSPrivacyAccessedAPIType"] as? String,
              category.hasPrefix("NSPrivacyAccessedAPICategory"),
              let reasons = api["NSPrivacyAccessedAPITypeReasons"] as? [String], !reasons.isEmpty,
              reasons.allSatisfy({ $0.wholeMatch(of: #/[A-Z0-9]{4}\.[0-9]+/#) != nil }) else { return false }
    }
    guard accessed.contains(where: {
        $0["NSPrivacyAccessedAPIType"] as? String == "NSPrivacyAccessedAPICategoryUserDefaults" &&
        ($0["NSPrivacyAccessedAPITypeReasons"] as? [String])?.contains("CA92.1") == true
    }) else { return false }
    var types = Set<String>()
    for item in collected {
        guard let type = item["NSPrivacyCollectedDataType"] as? String,
              types.insert(type).inserted,
              isFalse(item["NSPrivacyCollectedDataTypeLinked"]),
              isFalse(item["NSPrivacyCollectedDataTypeTracking"]),
              item["NSPrivacyCollectedDataTypePurposes"] as? [String] == ["NSPrivacyCollectedDataTypePurposeAppFunctionality"]
        else { return false }
    }
    return types == ["NSPrivacyCollectedDataTypeCustomerSupport", "NSPrivacyCollectedDataTypePhotosorVideos",
                     "NSPrivacyCollectedDataTypeOtherDiagnosticData"]
}

print("本機未簽名 Release 產品檢查；授權、人工審查、真機 QA、簽名及 Apple 審核須另行確認。")
let info = plist("Info.plist") ?? [:]
let id = info["CFBundleIdentifier"] as? String ?? ""
let version = info["CFBundleShortVersionString"] as? String ?? ""
let build = info["CFBundleVersion"] as? String ?? ""
print("產品：\(id) \(version) (\(build))")
require(info["CFBundleSupportedPlatforms"] as? [String] == ["iPhoneOS"] &&
        info["UIDeviceFamily"] as? [Int] == [1], "Info.plist 必須指定 iPhoneOS、僅支援 iPhone")
require(id == "app.lexvane", "Bundle ID 必須是 app.lexvane")
require(version.wholeMatch(of: #/[0-9]+\.[0-9]+\.[0-9]+/#) != nil, "行銷版本須為三段數字")
require(build.wholeMatch(of: #/[1-9][0-9]{0,3}(\.[0-9]{1,2}){0,2}/#) != nil, "建置版本缺失或格式錯誤")
require(validIcon(info), "缺少有效 AppIcon 宣告、Assets.car 或 iPhone 120×120 圖示")
let policy = (info["LexvanePrivacyPolicyURL"] as? String).flatMap { URL(string: $0, encodingInvalidCharacters: false) }
require(policy?.scheme?.lowercased() == "https" && policy?.host?.isEmpty == false &&
        policy?.user == nil && policy?.password == nil, "LexvanePrivacyPolicyURL 缺失或不是有效的 HTTPS 網址")
let contact = info["LexvanePrivacyContact"] as? String ?? ""
require(contact.wholeMatch(of: #/[A-Za-z0-9_+-]+(?:\.[A-Za-z0-9_+-]+)*@(?:[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?\.)+[A-Za-z]{2,}/#) != nil,
        "LexvanePrivacyContact 缺失或不是有效的電子郵件地址")
require(isFalse(info["ITSAppUsesNonExemptEncryption"]), "ITSAppUsesNonExemptEncryption 必須為 NO")
require(validPrivacyManifest(), "PrivacyInfo.xcprivacy 須宣告 CA92.1 及三種回報資料用於 AppFunctionality（未連結、不追蹤）")
require(matchesSource("FSRS-LICENSE.txt"), "FSRS-LICENSE.txt 缺失或與原始授權檔不符")
require(matchesSource("planning/v1/contracts/policy-v1.json"), "policy-v1.json 缺失或與產品規則不符")

let previewMarkers = ["demo-3", "demo-01", "The climbers had to abandon their attempt to reach the summit."]
if info["CFBundleExecutable"] as? String == "Lexvane", let binary = resource("Lexvane") {
    // Only ReportPost's production configuration embeds this full URL. The bug URL is derived from it.
    let contentEndpoint = "https://reports.lexvane.app/v1/reports"
    require(binary.range(of: Data((contentEndpoint + "\0").utf8)) != nil,
            "正式內容回報未啟用：執行檔找不到 \(contentEndpoint)")
    for forbidden in ["reports.lexvane.app/beta", "127.0.0.1:8787", "localhost:8787"] + previewMarkers {
        require(binary.range(of: Data(forbidden.utf8)) == nil, "執行檔含測試標記：\(forbidden)")
    }
} else {
    failures.append("缺少 Lexvane 執行檔或 CFBundleExecutable 錯誤")
}

if let vocabulary = resource("LexvaneVocabulary.index"), !vocabulary.isEmpty {
    let hash = SHA256.hash(data: vocabulary).map { String(format: "%02x", $0) }.joined()
    require(info["LexvaneIndexSHA256"] as? String == hash, "正式詞庫指紋不符")
    for marker in previewMarkers {
        require(vocabulary.range(of: Data(marker.utf8)) == nil, "LexvaneVocabulary.index 含 Debug 詞條標記：\(marker)")
    }
} else {
    failures.append("缺少正式詞庫 LexvaneVocabulary.index 或檔案為空，無法驗證詞庫")
}
for failure in failures { print("阻塞：\(failure)") }
if !failures.isEmpty { exit(1) }
