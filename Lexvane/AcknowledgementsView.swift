import SwiftUI

struct AcknowledgementsView: View {
    let sources: [VocabularyPack.Source]
    let wordlist: VocabularyPack.Wordlist?

    nonisolated private static let repository = URL(string: "https://github.com/woodengrass/lexvane/blob/main/")!
    private static let registry: [Reference] = {
        guard let url = Bundle.main.url(forResource: "registry", withExtension: "jsonl"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        return text.split(separator: "\n").compactMap { try? decoder.decode(Reference.self, from: Data($0.utf8)) }
    }()

    var body: some View {
        List {
            Section("詞庫") {
                if !sources.isEmpty {
                    Link("Lexvane 詞庫 · CC BY-SA 4.0", destination: Self.repository.appending(path: "docs/dictionary-license.md"))
                }
                ForEach(sources, id: \.id) { source in
                    let reference = Self.registry.first { $0.id == source.id }
                    switch source.id {
                    case "S16":
                        sourceRow(
                            title: "Open English WordNet 2026",
                            author: "Open English WordNet Team · Princeton University",
                            url: URL(string: "https://github.com/globalwordnet/english-wordnet/releases/tag/\(source.version)"),
                            credit: "已翻譯及改寫", licence: "CC BY 4.0",
                            licenceURL: URL(string: "https://creativecommons.org/licenses/by/4.0/")
                        )
                    case "S17":
                        DisclosureGroup("Princeton WordNet 3.1 授權") {
                            sourceRow(title: "WordNet 3.1", author: "Princeton University", url: reference?.locator,
                                      licence: "WordNet 授權原文", licenceURL: reference?.locator)
                            Text(source.license).font(.footnote).textSelection(.enabled)
                        }
                    case "S28":
                        sourceRow(
                            title: "English Wiktionary",
                            author: "Wiktionary 貢獻者 · Kaikki.org / Wiktextract",
                            url: URL(string: "https://en.wiktionary.org/"),
                            credit: "已翻譯及改寫", licence: "CC BY-SA 4.0",
                            licenceURL: URL(string: "https://creativecommons.org/licenses/by-sa/4.0/")
                        )
                    case "S01":
                        // Older packs list CEEC as a source; its credit is shown separately below.
                        EmptyView()
                    default:
                        DisclosureGroup(reference?.title ?? source.id) {
                            if let reference { referenceRow(reference) }
                            Text(source.attribution)
                            Text(source.license).font(.footnote).textSelection(.enabled)
                        }
                    }
                }
            }
            if let ceec = Self.registry.first(where: { $0.id == "S01" }) {
                Section("大考中心") {
                    sourceRow(title: wordlist?.title ?? ceec.title, author: wordlist?.publisher ?? ceec.publisher,
                              url: wordlist.flatMap { URL(string: $0.locator) } ?? ceec.locator,
                              credit: "多數收錄單字依此詞表選定，其餘由 Lexvane 補充。原詞表不適用 CC 授權。Lexvane 不是大考中心的官方產品。",
                              licence: "原詞表權利說明", licenceURL: ceec.rightsURL)
                }
            }
            Section("開放原始碼") {
                DisclosureGroup("FSRS · BSD 3-Clause") {
                    sourceRow(title: "FSRS-6", author: "Open Spaced Repetition",
                              url: URL(string: "https://github.com/open-spaced-repetition/fsrs-rs/tree/v6.6.2"),
                              licence: "BSD 3-Clause", licenceURL: Self.repository.appending(path: "FSRS-LICENSE.txt"))
                    if let url = Bundle.main.url(forResource: "FSRS-LICENSE", withExtension: "txt"),
                       let license = try? String(contentsOf: url, encoding: .utf8) {
                        Text(license).font(.footnote).textSelection(.enabled)
                    }
                }
            }
            Section {
                NavigationLink("參考資料清冊") {
                    List(Self.registry.filter { !["S01", "S16", "S17", "S28"].contains($0.id) }) { reference in
                        referenceRow(reference)
                    }
                    .navigationTitle("參考資料清冊")
                    .navigationBarTitleDisplayMode(.inline)
                }
            }
        }
        .navigationTitle("授權與致謝")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func referenceRow(_ reference: Reference) -> some View {
        sourceRow(title: reference.title, author: reference.publisher, url: reference.locator,
                  licence: "權利說明", licenceURL: reference.rightsURL)
    }

    private func sourceRow(title: String, author: String, url: URL?, credit: String? = nil,
                           licence: String, licenceURL: URL?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if let url { Link(title, destination: url) } else { Text(title) }
            Text(author).font(.subheadline).foregroundStyle(.secondary)
            if let credit { Text(credit).font(.footnote).foregroundStyle(.secondary) }
            if let licenceURL {
                Link(licence, destination: licenceURL).font(.subheadline)
            }
        }
        .buttonStyle(.borderless)
        .padding(.vertical, 4)
    }

    private struct Reference: Decodable, Identifiable {
        let id: String
        let title: String
        let publisher: String
        let locator: URL
        let licenseTextRef: String

        enum CodingKeys: String, CodingKey {
            case id = "source_id"
            case title, publisher, locator
            case licenseTextRef = "license_text_ref"
        }

        var rightsURL: URL {
            AcknowledgementsView.repository.appending(path: "content/sources/\(licenseTextRef)")
        }
    }
}
