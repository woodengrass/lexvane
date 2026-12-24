import CryptoKit
import Darwin
import Foundation
import SQLite3

enum BackupFailure: Error {
    case wrongFormat, newer, damaged, incompatible, replay, tooLarge, cleanup
}

private extension StudyEvent {
    var enrollmentIDs: [String] {
        switch self {
        case .added(let ids, _, _, _): ids
        case .exam(let exam): exam.items.compactMap(\.wordID)
        case .examRevision(let revision): revision.inserted.compactMap(\.item.wordID)
        case .connectExamTerms(_, let connections): connections.compactMap(\.wordID)
        default: []
        }
    }
}

/// A logical snapshot. Only data crosses the Files boundary, never SQLite schema,
/// triggers, freelist pages or sidecars. The checksum detects accidental damage.
struct StudyBackup: Codable, Sendable {
    struct Exposure: Codable {
        let word: String
        let latest: Double
    }

    struct LivePlan: Codable, Sendable {
        let index: Int
        let ranking: PlanOrder
    }

    static let signature = Data("Lexvane Backup\n".utf8)
    static let maximumSize = 256 * 1024 * 1024
    static let version: UInt8 = 7
    let catalogVersion: String
    var events: [Data] = []
    var exposures: [Exposure] = []
    var unavailableAtExport: [String] = []
    var senses: [String]? = []
    var livePlan: LivePlan?

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let json = try encoder.encode(self)
        guard json.count <= Self.maximumSize else { throw BackupFailure.tooLarge }
        let payload = try StudyHistory.pack(json, limit: Self.maximumSize)
        var data = Self.signature
        data.append(Self.version)
        data.append(contentsOf: SHA256.hash(data: payload))
        guard data.count + payload.count <= Self.maximumSize else { throw BackupFailure.tooLarge }
        data.append(payload)
        return data
    }
}

extension StudyBackup {
    init(data: Data) throws {
        guard data.count <= Self.maximumSize else { throw BackupFailure.tooLarge }
        guard data.starts(with: Self.signature) else { throw BackupFailure.wrongFormat }
        let body = data.dropFirst(Self.signature.count)
        guard let version = body.first else { throw BackupFailure.damaged }
        guard version <= Self.version else { throw BackupFailure.newer }
        guard version == Self.version || version == 6 else { throw BackupFailure.incompatible }
        let digest = body.dropFirst().prefix(SHA256.byteCount)
        let payload = body.dropFirst(1 + SHA256.byteCount)
        guard digest.elementsEqual(SHA256.hash(data: payload)) else { throw BackupFailure.damaged }
        do {
            let json = try version == 6 ? payload : StudyHistory.unpack(Data(payload), limit: Self.maximumSize)
            self = try JSONDecoder().decode(Self.self, from: json)
        }
        catch { throw BackupFailure.damaged }
        guard !catalogVersion.isEmpty else { throw BackupFailure.incompatible }
        guard version == 6 || senses != nil else { throw BackupFailure.damaged }
    }

    fileprivate func populate(_ db: OpaquePointer) throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let seconds = try decoder.singleValueContainer().decode(Double.self)
            // Raw legacy rows can fall just outside the compact codec's
            // range. Still reject instants outside the calendar's usable range.
            guard abs(seconds) <= 1_000_000_000_000 else { throw BackupFailure.replay }
            return Date(timeIntervalSinceReferenceDate: seconds)
        }
        var version: String?
        if let livePlan, !events.indices.contains(livePlan.index) { throw BackupFailure.replay }
        do { try StudyHistory(senses: senses ?? []).saveSenses(db) }
        catch { throw BackupFailure.replay }
        for (index, data) in events.enumerated() {
            let event: StudyEvent
            do {
                guard let first = try StudyHistory.decode(data, senses: senses ?? [], decoder: decoder).first else {
                    throw BackupFailure.replay
                }
                event = first
            }
            catch { throw BackupFailure.replay }
            if case .edition(let edition, _) = event { version = edition.version }
            guard version != nil else { throw BackupFailure.replay }
            try StudySession.insert(event, original: data, into: db)
            if let livePlan, livePlan.index == index {
                let order = try livePlan.ranking.encoded()
                _ = try event.includingOrder(order)
                try withStatement(db, sql: "INSERT INTO current_plan VALUES (1, last_insert_rowid(), ?)") { row in
                    try order.withUnsafeBytes { bytes in
                        defer { sqlite3_clear_bindings(row) }
                        try check(sqlite3_bind_blob64(row, 1, bytes.baseAddress, UInt64(bytes.count), nil),
                                  expected: SQLITE_OK, database: db)
                        try check(sqlite3_step(row), expected: SQLITE_DONE, database: db)
                    }
                }
            }
        }
        guard version == catalogVersion else { throw BackupFailure.incompatible }
        try withStatement(db, sql: "INSERT INTO repeat_exposure (word, latest) VALUES (?, ?)") { statement in
            var seen = Set<String>()
            for item in exposures {
                guard !item.word.isEmpty, !item.word.utf8.contains(0), seen.insert(item.word).inserted,
                      (Date.distantPast ... Date.distantFuture).contains(Date(timeIntervalSince1970: item.latest))
                else { throw BackupFailure.replay }
                try item.word.withCString { word in
                    defer { sqlite3_clear_bindings(statement) }
                    try check(sqlite3_bind_text(statement, 1, word, -1, nil), expected: SQLITE_OK, database: db)
                    try check(sqlite3_bind_double(statement, 2, item.latest), expected: SQLITE_OK, database: db)
                    try check(sqlite3_step(statement), expected: SQLITE_DONE, database: db)
                    try check(sqlite3_reset(statement), expected: SQLITE_OK, database: db)
                }
            }
        }
    }
}

private struct BackupReplay {
    let unavailable: Set<String>
    let sourceVersion: String?
    var shown = Set<UUID>()

    mutating func validate(_ session: StudySession, _ event: StudyEvent, factsOnly: Bool) throws {
        func require(_ condition: Bool) throws {
            guard condition else { throw BackupFailure.replay }
        }
        let current = session.presentation
        let catalog = session.catalog
        if !factsOnly || sourceVersion == catalog.version {
            for id in event.enrollmentIDs where catalog.dictionary[catalog.currentID(id)] == nil && !unavailable.contains(id) {
                throw BackupFailure.incompatible
            }
        }
        switch event {
        case .added(_, _, let count, _): try require((count ?? 0) >= 0)
        case .budget(let minutes, _, let count):
            try require((1...1440).contains(minutes) && (count ?? 0) >= 0)
        case .todayBudget(let minutes, _, let count):
            try require((1...1440).contains(minutes ?? 1) && (count ?? 0) >= 0)
        case .planned(_, let order, let count, _, _, _, let keep, _) where !factsOnly:
            try require((count ?? 0) >= 0 && (order ?? []).allSatisfy(session.enrolled.contains))
            if keep == true, let order { try require(order.count >= session.index) }
        case .activity(_, let seconds, _):
            try require((0...86400).contains(seconds))
        case .shown(let item):
            let question = item.exercise
            try require(current == nil && shown.insert(item.id).inserted && !item.version.isEmpty
                        && (factsOnly || session.enrolled.contains(question.entry.id)) && (0...30).contains(item.delaySeconds))
            if let version = item.delayExperimentVersion {
                guard version == ChoiceDelayExperiment.version else { throw BackupFailure.incompatible }
                try require(question.mode == .delayed && (2...4).contains(item.delaySeconds)
                            && item.duration?.delay == item.delaySeconds)
            }
            if question.mode == .card { try require(question.options.isEmpty) }
            else {
                try require(question.options.count >= 2 && question.options.contains(question.entry)
                            && Set(question.options.map(\.id)).count == question.options.count)
            }
            if let duration = item.duration {
                try require(duration.seed > 0 && duration.seconds > 0 && duration.entryID == question.entry.id)
            }
        case .slice(let slice):
            try require(current?.id == slice.id && (0...86400).contains(slice.seconds))
        case .recognized(let id, let option, _, _, let evidence):
            try require(current?.id == id && session.revealed && session.feedback == nil
                        && current?.exercise.options.contains { $0.id == option } == true)
            guard evidence.version == 2 else { throw BackupFailure.incompatible }
        case .rated(let id, _, _, _, _):
            try require(current?.id == id && session.revealed && current?.exercise.mode == .card)
        case .suspended(let id, _):
            try require(session.answers.contains { $0.presentationID == id })
        case .advanced(let id, _, _):
            try require(current?.id == id && session.feedback != nil)
        case .revealed(let id, _):
            try require(current?.id == id && !session.revealed)
        case .expired(let id, _):
            try require(current?.id == id && session.feedback == nil)
        case .phase(let id, _, _), .resumedAnswer(let id, _):
            try require(current?.id == id)
        default:
            break
        }
    }
}

struct StudyStore: Sendable {
    let folder: URL
    let catalog: Catalog
    let policy: PracticePolicy
    var build = StudyEdition.currentBuild

    private var current: URL { folder.appending(path: "Study", directoryHint: .isDirectory) }
    private var staging: URL { folder.appending(path: "Study.pending", directoryHint: .isDirectory) }
    private var legacy: URL { folder.appending(path: "practice.sqlite") }
    private var database: URL {
        FileManager.default.fileExists(atPath: current.path) ? current.appending(path: "practice.sqlite") : legacy
    }

    func open(history: StudySession.AnswerHistory = .full) throws -> StudySession {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try cleanup()
        let url = database
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        }
        return try StudySession(catalog: catalog, url: url, policy: policy, history: history, build: build)
    }

    func export() throws -> Data {
        var snapshot = try StudySession.database(at: database).withDatabase { db in
            var backup = StudyBackup(catalogVersion: catalog.version)
            backup.senses = try StudyHistory.readSenses(db)
            let rows = """
                SELECT e.data, p.ranking FROM events e LEFT JOIN current_plan p ON p.event = e.id
                WHERE e.expires IS NULL OR e.expires > unixepoch() ORDER BY e.id
                """
            try withStatement(db, sql: rows) { statement in
                while true {
                    let code = sqlite3_step(statement)
                    if code == SQLITE_DONE { break }
                    try check(code, expected: SQLITE_ROW, database: db)
                    guard let bytes = sqlite3_column_blob(statement, 0) else { throw BackupFailure.damaged }
                    let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
                    if let ranking = sqlite3_column_blob(statement, 1) {
                        let order = Data(bytes: ranking, count: Int(sqlite3_column_bytes(statement, 1)))
                        backup.livePlan = try .init(index: backup.events.count, ranking: PlanOrder.decode(order))
                    }
                    backup.events.append(data)
                }
            }
            let repeats = """
                SELECT word, latest FROM repeat_exposure
                WHERE latest > unixepoch() - 90 * 86400 ORDER BY latest, rowid
                """
            try withStatement(db, sql: repeats) { statement in
                while true {
                    let code = sqlite3_step(statement)
                    if code == SQLITE_DONE { break }
                    try check(code, expected: SQLITE_ROW, database: db)
                    guard let word = sqlite3_column_text(statement, 0) else { throw BackupFailure.damaged }
                    backup.exposures.append(.init(word: String(cString: word), latest: sqlite3_column_double(statement, 1)))
                }
            }
            return backup
        }
        let decoder = JSONDecoder()
        var referenced = Set<String>()
        // History pages contain only completed questions, activity or a
        // comparison. Membership edits always remain individual events.
        for data in snapshot.events where !StudyHistory.packed(data) {
            referenced.formUnion(try decoder.decode(StudyEvent.self, from: data).enrollmentIDs)
        }
        snapshot.unavailableAtExport = referenced.subtracting(catalog.words.map(\.id)).subtracting(catalog.replacements.keys).sorted()
        return try snapshot.encoded()
    }

    func prepare(_ backup: StudyBackup?) throws -> sending StudySession {
        try discardStaging()
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.complete])
        do {
            var replay = BackupReplay(unavailable: Set(backup?.unavailableAtExport ?? []), sourceVersion: backup?.catalogVersion)
            let session = try StudySession(catalog: catalog, url: staging.appending(path: "practice.sqlite"), policy: policy,
                                           populate: { try backup?.populate($0) },
                                           validateReplay: { try replay.validate($0, $1, factsOnly: $2) },
                                           backupHistory: backup.map { $0.senses == nil ? .legacy : .packed }, build: build)
            guard session.presentation?.exercise.entry.word.isEmpty != true,
                  session.answers.suffix(2).allSatisfy({ !$0.exercise.entry.word.isEmpty }) else {
                throw BackupFailure.replay
            }
            return session
        } catch {
            try discardStaging()
            if error is StudySession.HistoryRewriteMismatch { throw BackupFailure.replay }
            throw error
        }
    }

    // Swap entire directories so even an unreadable DB and its WAL stay together.
    func install(_ prepared: StudySession, replacing old: StudySession?) throws {
        guard prepared.file.fileURL == staging.appending(path: "practice.sqlite") else { throw BackupFailure.replay }
        old?.file.endPractice()
        prepared.file.endPractice()
        let flags = FileManager.default.fileExists(atPath: current.path) ? RENAME_SWAP : RENAME_EXCL
        guard renamex_np(staging.path, current.path, UInt32(flags)) == 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            try discardStaging()
            throw error
        }
        old?.file.retired = true
        prepared.file = StudySession.database(at: current.appending(path: "practice.sqlite"))
        do { try cleanup() }
        catch { throw BackupFailure.cleanup }
    }

    private func discardStaging() throws {
        if FileManager.default.fileExists(atPath: staging.path) { try FileManager.default.removeItem(at: staging) }
    }

    private func cleanup() throws {
        // After an interruption, only the promoted directory is authoritative.
        try discardStaging()
        guard FileManager.default.fileExists(atPath: current.path) else { return }
        for suffix in ["", "-wal", "-shm", "-journal"] {
            let path = legacy.path + suffix
            if FileManager.default.fileExists(atPath: path) { try FileManager.default.removeItem(atPath: path) }
        }
    }
}
