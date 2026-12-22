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
        case .added(let ids, _, _, _, _): ids
        case .exam(let exam): exam.items.compactMap(\.wordID)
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

    static let signature = Data("Lexvane Backup\n".utf8)
    static let maximumSize = 256 * 1024 * 1024
    // Version 5 needs a reader that understands merged sense IDs and the
    // migration event. Keep exports from catalogs without merges at v4.
    static let version: UInt8 = 5
    var mergedSenses: Bool?
    let catalogVersion: String
    var events: [Data] = []
    var exposures: [Exposure] = []
    // Older backups did not distinguish a pre-existing gap from a new loss on import.
    var unavailableAtExport: [String]?

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let payload = try encoder.encode(self)
        var data = Self.signature
        data.append(mergedSenses == true ? Self.version : 4)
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
        guard version >= 1 else { throw BackupFailure.incompatible }
        let digest = body.dropFirst().prefix(SHA256.byteCount)
        let payload = body.dropFirst(1 + SHA256.byteCount)
        guard digest.elementsEqual(SHA256.hash(data: payload)) else { throw BackupFailure.damaged }
        do { self = try JSONDecoder().decode(Self.self, from: payload) }
        catch { throw BackupFailure.damaged }
        guard !catalogVersion.isEmpty else { throw BackupFailure.incompatible }
    }

    fileprivate func populate(_ db: OpaquePointer) throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let date = Date(timeIntervalSinceReferenceDate: try decoder.singleValueContainer().decode(Double.self))
            guard (.distantPast ... Date.distantFuture).contains(date) else { throw BackupFailure.replay }
            return date
        }
        for data in events {
            let event: StudyEvent
            do { event = try decoder.decode(StudyEvent.self, from: data) }
            catch { throw BackupFailure.replay }
            // Keep the actual question, model and mapping bytes, including legacy fields.
            // Derive expiration through the same policy as live writes.
            try StudySession.insert(event, original: data, into: db)
        }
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

/// Normal replay tolerates obsolete transitions. An import must not silently
/// drop an enrollment, lose an answer or leave an unusable current question.
private struct BackupReplay {
    private let available: Set<String>
    private let knownUnavailable: Set<String>
    private let legacySameCatalog: Bool
    private var historical = Set<String>()
    private var unverified = Set<String>()
    private var needsSuccessor = Set<String>()
    private var shown = Set<UUID>()

    init(catalog: Catalog, backup: StudyBackup?) {
        available = Set(catalog.words.map(\.id))
        // Only a correction for the exported catalog can explain a newly missing enrollment.
        let withdrawals = backup.map { backup in
            catalog.corrections.filter { $0.applies(to: backup.catalogVersion) }
        } ?? []
        knownUnavailable = Set(backup?.unavailableAtExport ?? []).union(withdrawals.flatMap(\.affectedSenseIDs))
        legacySameCatalog = backup?.unavailableAtExport == nil && backup?.catalogVersion == catalog.version
    }

    func finish(_ session: StudySession) throws {
        // An earlier edition's transition may be the only link from a
        // predecessor to a second-generation successor.
        guard unverified.isEmpty, needsSuccessor.allSatisfy({ available.contains(session.studyID($0)) })
        else { throw BackupFailure.incompatible }
    }

    mutating func validate(_ session: StudySession, _ event: StudyEvent) throws {
        func require(_ condition: Bool) throws {
            guard condition else { throw BackupFailure.replay }
        }
        func checkTarget(_ count: Int?) throws {
            if let count { try require(count >= 0) }
        }
        // Live enrollment omits retired entries. Validate their original membership
        // in event order without putting them back in the current study queue.
        for id in event.enrollmentIDs where !available.contains(session.catalog.currentID(id)) {
            if historical.insert(id).inserted && !knownUnavailable.contains(id) {
                if legacySameCatalog {
                    // For legacy files require an earlier version's question or a valid undo.
                    unverified.insert(id)
                } else {
                    needsSuccessor.insert(id)
                }
            }
        }
        func enrolled(_ id: String) -> Bool { session.enrolled.contains(session.studyID(id)) || historical.contains(id) }
        let current = session.presentation
        switch event {
        case .added(_, _, let count, _, _):
            try checkTarget(count)
        case .undidAddition(let ids):
            try require(!ids.isEmpty && Set(ids).isSubset(of: session.lastAdditionIDs))
            historical.subtract(ids)
            unverified.subtract(ids)
        case .removedAdditions(let ids, _):
            try require(!ids.isEmpty && Set(ids).count == ids.count && ids.allSatisfy(session.isPersonallyAdded))
            let removed = Set(ids).subtracting(session.examEnrollmentIDs)
            historical.subtract(removed)
            unverified.subtract(removed)
        case .reconcileExamEnrollment:
            let scope = Set(session.exams.flatMap { $0.items.compactMap(\.wordID) })
            historical = historical.filter { scope.contains($0) || session.isPersonallyAdded($0) }
        case .budget(let minutes, _, let count):
            try require((1...1440).contains(minutes))
            try checkTarget(count)
        case .todayBudget(let minutes, _, let count):
            if let minutes { try require((1...1440).contains(minutes)) }
            try checkTarget(count)
        case .planned(_, let order, let count, _, _, _, _, let runs, _):
            try checkTarget(count)
            if let order { try require(order.allSatisfy(enrolled)) }
            for run in runs ?? [] {
                try require(session.enrollmentIDs[run.start..<(run.start + run.count)].allSatisfy(enrolled))
            }
        case .activity(_, let seconds, _):
            try require((0...86400).contains(seconds))
        case .shown(let item):
            let question = item.exercise
            try require(current == nil && shown.insert(item.id).inserted && !item.version.isEmpty
                        && enrolled(question.entry.id) && (0...30).contains(item.delaySeconds))
            if let version = item.delayExperimentVersion {
                guard version == ChoiceDelayExperiment.version else { throw BackupFailure.incompatible }
                try require(question.mode == .delayed && (2...4).contains(item.delaySeconds)
                            && item.duration?.delay == item.delaySeconds)
            }
            if item.version != session.catalog.version { unverified.remove(question.entry.id) }
            if question.mode == .card { try require(question.options.isEmpty) }
            else {
                try require((2...8).contains(question.options.count) && question.options.contains(question.entry)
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
            if let evidence, !(1...2).contains(evidence.version) { throw BackupFailure.incompatible }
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
        case .phase(let id, _, _), .draft(let id, _, _), .resumedAnswer(let id, _):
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
        return try StudySession(catalog: catalog, url: url, policy: policy, history: history)
    }

    func export() throws -> Data {
        var snapshot = try StudySession.database(at: database).withDatabase { db in
            var backup = StudyBackup(catalogVersion: catalog.version)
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
                        let event = try JSONDecoder().decode(StudyEvent.self, from: data)
                        let encoder = JSONEncoder()
                        encoder.outputFormatting = [.sortedKeys]
                        backup.events.append(try encoder.encode(event.includingOrder(order)))
                    } else {
                        backup.events.append(data)
                    }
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
        for data in snapshot.events {
            referenced.formUnion(try decoder.decode(StudyEvent.self, from: data).enrollmentIDs)
        }
        snapshot.unavailableAtExport = referenced.subtracting(catalog.words.map(\.id)).subtracting(catalog.replacements.keys).sorted()
        if !catalog.replacements.isEmpty { snapshot.mergedSenses = true }
        return try snapshot.encoded()
    }

    func prepare(_ backup: StudyBackup?) throws -> sending StudySession {
        try discardStaging()
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.complete])
        do {
            var replay = BackupReplay(catalog: catalog, backup: backup)
            let session = try StudySession(catalog: catalog, url: staging.appending(path: "practice.sqlite"), policy: policy,
                                           populate: { try backup?.populate($0) },
                                           validateReplay: { try replay.validate($0, $1) })
            try replay.finish(session)
            return session
        } catch {
            try discardStaging()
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
