import Compression
import Foundation
import SQLite3
import Synchronization

private extension StudyEvent {
    var attemptID: UUID? {
        switch self {
        case .slice(let slice): slice.id
        case .revealed(let id, _), .phase(let id, _, _), .resumedAnswer(let id, _),
             .recognized(let id, _, _, _, _), .rated(let id, _, _, _, _), .advanced(let id, _, _): id
        default: nil
        }
    }
}

// These are disposable, digest-checked local caches. Split only the large
// per-sense dictionaries so opening one is not gated by a single decoder.
enum StudyCheckpoint {
    static let compact = CodingUserInfoKey(rawValue: "studyCheckpoint")!

    private static func parallel<T: Sendable, U: Sendable>(
        _ parts: [T], _ work: @Sendable (T) throws -> U
    ) throws -> [U] {
        let results = Mutex<[Int: Result<U, Error>]>([:])
        DispatchQueue.concurrentPerform(iterations: parts.count) { i in
            let result = Result { try work(parts[i]) }
            results.withLock { $0[i] = result }
        }
        return try results.withLock { values in try parts.indices.map { try values[$0]!.get() } }
    }

    static func encode<Model: Codable, Key: Codable & Hashable & Sendable, Value: Codable & Sendable>(
        _ model: Model, splitting field: WritableKeyPath<Model, [Key: Value]>
    ) throws -> Data {
        let members = model[keyPath: field]
        if members.count < 256 { return try JSONEncoder().encode(model) }
        var core = model
        core[keyPath: field] = [:]
        var groups = Array(repeating: [Key: Value](), count: min(16, members.count / 256))
        for (i, pair) in members.enumerated() { groups[i % groups.count][pair.key] = pair.value }
        let chunks = try parallel(groups) { group in
            let encoder = JSONEncoder()
            encoder.userInfo[compact] = true
            return try (encoder.encode(group) as NSData).compressed(using: .zlib) as Data
        }
        let header = try (JSONEncoder().encode(core) as NSData).compressed(using: .zlib) as Data
        return try PropertyListEncoder().encode([header] + chunks)
    }

    static func decode<Model: Codable, Key: Codable & Hashable & Sendable, Value: Codable & Sendable>(
        _ stored: Data, splitting field: WritableKeyPath<Model, [Key: Value]>
    ) throws -> Model {
        if stored.first == 123 { return try JSONDecoder().decode(Model.self, from: stored) }
        let parts = try PropertyListDecoder().decode([Data].self, from: stored)
        guard parts.count >= 2 else { throw CocoaError(.fileReadCorruptFile) }
        let header = try (parts[0] as NSData).decompressed(using: .zlib) as Data
        var result = try JSONDecoder().decode(Model.self, from: header)
        let chunks = try parallel(Array(parts.dropFirst())) { part in
            try JSONDecoder().decode([Key: Value].self, from: (part as NSData).decompressed(using: .zlib) as Data)
        }
        var members = [Key: Value](minimumCapacity: chunks.reduce(0) { $0 + $1.count })
        for chunk in chunks {
            try members.merge(chunk) { _, _ in throw CocoaError(.fileReadCorruptFile) }
        }
        result[keyPath: field] = members
        return result
    }
}

/// The codes below name the *original* senses, including ones no longer
/// shipped. Catalog replacements apply only when the learner model replays.
struct StudyHistory {
    private(set) var senses: [String]
    private var codes: [String: Int]

    init(senses: [String]) throws {
        self.senses = senses
        codes = [:]
        for (i, id) in senses.enumerated() {
            guard !id.isEmpty, codes.updateValue(i, forKey: id) == nil else { throw Self.corrupt }
        }
    }

    static func readSenses(_ db: OpaquePointer) throws -> [String] {
        try withStatement(db, sql: "SELECT id, name FROM study_senses ORDER BY id") { row in
            var result: [String] = []
            while true {
                let status = sqlite3_step(row)
                if status == SQLITE_DONE { return result }
                try check(status, expected: SQLITE_ROW, database: db)
                guard sqlite3_column_int64(row, 0) == result.count, let value = sqlite3_column_text(row, 1) else {
                    throw corrupt
                }
                result.append(String(decoding: UnsafeBufferPointer(start: value, count: Int(sqlite3_column_bytes(row, 1))), as: UTF8.self))
            }
        }
    }

    func saveSenses(_ db: OpaquePointer, from start: Int = 0) throws {
        try withStatement(db, sql: "INSERT INTO study_senses(id, name) VALUES (?, ?)") { row in
            for i in start..<senses.count {
                try senses[i].withCString { text in
                    defer { sqlite3_clear_bindings(row) }
                    try check(sqlite3_bind_int64(row, 1, Int64(i)), expected: SQLITE_OK, database: db)
                    try check(sqlite3_bind_text64(row, 2, text, UInt64(senses[i].utf8.count), nil, UInt8(SQLITE_UTF8)),
                              expected: SQLITE_OK, database: db)
                    try check(sqlite3_step(row), expected: SQLITE_DONE, database: db)
                    try check(sqlite3_reset(row), expected: SQLITE_OK, database: db)
                }
            }
        }
    }

    private mutating func code(_ id: String) throws -> Int {
        guard !id.isEmpty else { throw Self.corrupt }
        if let code = codes[id] { return code }
        let code = senses.count
        codes[id] = code
        senses.append(id)
        return code
    }

    private static var corrupt: CocoaError { CocoaError(.fileReadCorruptFile) }
    static func packed(_ data: Data) -> Bool { data.first == 0 }
    private static let limit = 1_048_576

    // Bound decompression before allocating: these pages can also arrive from Files.
    static func pack(_ bytes: Data, limit: Int = limit) throws -> Data {
        guard !bytes.isEmpty, bytes.count <= limit else { throw corrupt }
        var result = Data(count: bytes.count + 256)
        let n = result.withUnsafeMutableBytes { output in
            bytes.withUnsafeBytes { input in
                compression_encode_buffer(output.baseAddress!.assumingMemoryBound(to: UInt8.self), output.count,
                                          input.baseAddress!.assumingMemoryBound(to: UInt8.self), input.count, nil, COMPRESSION_ZLIB)
            }
        }
        var header = Writer()
        header.byte(0)
        header.int(bytes.count)
        header.data.append(n > 0 && n < bytes.count ? result.prefix(n) : bytes)
        return header.data
    }

    static func unpack(_ data: Data, limit: Int = limit) throws -> Data {
        var header = Reader(data: data)
        guard try header.byte() == 0 else { throw corrupt }
        let size = try header.int()
        let payload = data.dropFirst(header.offset)
        guard (1...limit).contains(size), !payload.isEmpty, payload.count <= size else { throw corrupt }
        if payload.count == size { return Data(payload) }
        var bytes = Data(count: size + 1)
        let n = bytes.withUnsafeMutableBytes { output in
            payload.withUnsafeBytes { input in
                compression_decode_buffer(output.baseAddress!.assumingMemoryBound(to: UInt8.self), output.count,
                                          input.baseAddress!.assumingMemoryBound(to: UInt8.self), input.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard n == size else { throw corrupt }
        bytes.removeLast()
        return bytes
    }

    private struct Writer {
        var data = Data()
        var previousDay: StudyDay?
        var clock: Date?

        mutating func byte(_ value: UInt8) { data.append(value) }
        mutating func int(_ value: Int) {
            var n = UInt(bitPattern: value)
            while n >= 128 {
                byte(UInt8(truncatingIfNeeded: n) | 128)
                n >>= 7
            }
            byte(UInt8(n))
        }
        mutating func number(_ value: Double) {
            withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        }
        // A timing slice normally ends at the following tap. Save its
        // timestamp separately only when the two instants actually differ.
        mutating func date(_ value: Date) {
            flag(clock != value)
            if clock != value { number(value.timeIntervalSinceReferenceDate) }
            clock = value
        }
        mutating func seconds(_ value: Double) {
            number(value)
            clock?.addTimeInterval(value)
        }
        mutating func flag(_ value: Bool?) { byte(value == nil ? 2 : value == true ? 1 : 0) }
        mutating func day(_ day: StudyDay) {
            flag(day != previousDay)
            if day != previousDay {
                number(day.start.timeIntervalSinceReferenceDate)
                int(day.offset)
                previousDay = day
            }
        }
        mutating func text(_ value: String) {
            int(value.utf8.count)
            data.append(contentsOf: value.utf8)
        }
    }

    private struct Reader {
        let data: Data
        var offset = 0
        var previousDay: StudyDay?
        var clock: Date?

        mutating func byte() throws -> UInt8 {
            guard offset < data.count else { throw corrupt }
            defer { offset += 1 }
            return data[offset]
        }
        mutating func int() throws -> Int {
            var value = 0
            for shift in stride(from: 0, to: 64, by: 7) {
                let b = try byte()
                if shift == 63 && b > 1 { throw corrupt }
                value |= Int(b & 127) << shift
                if b < 128 { return value }
            }
            throw corrupt
        }
        mutating func read<T>(_ type: T.Type) throws -> T {
            let count = MemoryLayout<T>.size
            guard data.count - offset >= count else { throw corrupt }
            defer { offset += count }
            return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: type) }
        }
        mutating func number() throws -> Double {
            let value = Double(bitPattern: UInt64(littleEndian: try read(UInt64.self)))
            guard value.isFinite else { throw corrupt }
            return value
        }
        mutating func instant() throws -> Date {
            let value = Date(timeIntervalSinceReferenceDate: try number())
            guard (Date.distantPast ... Date.distantFuture).contains(value) else { throw corrupt }
            return value
        }
        mutating func date() throws -> Date {
            if try flag() == true { clock = try instant() }
            guard let clock, (Date.distantPast ... Date.distantFuture).contains(clock) else { throw corrupt }
            return clock
        }
        mutating func seconds() throws -> Double {
            let value = try number()
            clock?.addTimeInterval(value)
            return value
        }
        mutating func flag() throws -> Bool? {
            switch try byte() {
            case 0: false
            case 1: true
            case 2: nil
            default: throw corrupt
            }
        }
        mutating func day() throws -> StudyDay {
            if try flag() == true {
                let day = try StudyDay(start: instant(), offset: int())
                guard (-86400...86400).contains(day.offset) else { throw corrupt }
                previousDay = day
            }
            guard let previousDay else { throw corrupt }
            return previousDay
        }
        mutating func text() throws -> String {
            let n = try int()
            guard (0...data.count - offset).contains(n),
                  let value = String(data: data[offset..<(offset + n)], encoding: .utf8) else { throw corrupt }
            offset += n
            return value
        }
        mutating func item<T>(_ values: [T]) throws -> T {
            let index = try int()
            guard values.indices.contains(index) else { throw corrupt }
            return values[index]
        }
    }

    private enum Tag: UInt8 {
        case shown = 1, slice, revealed, phase, recognized, rated, advanced, activity, resumedAnswer, reference
    }
    private static let modes: [Exercise.Mode] = [.card, .choice, .delayed]
    private static let displays: [DurationEstimate.Display] = [.answerOnly, .standard, .usage, .options]
    private static let phases: [StudyPhase] = [.recall, .reading, .example, .waiting, .choosing, .feedback, .correction]

    // Pages contain complete attempts, or just the prompt of an older
    // interrupted attempt. The live prompt and reportable answers stay verbatim.
    private mutating func encodePage(_ events: [StudyEvent]) throws -> Data {
        var w = Writer()
        var version = ""
        var question: Presentation?
        var attempt: UUID?
        for event in events {
            if let id = event.attemptID, id != attempt {
                // A lookup, edit or checkpoint can split an attempt. Keep
                // its remaining rows compact without moving that boundary.
                w.byte(Tag.reference.rawValue)
                withUnsafeBytes(of: id.uuid) { w.data.append(contentsOf: $0) }
                question = nil
                attempt = id
            }
            switch event {
            case .shown(let p):
                let q = p.exercise
                question = p
                attempt = p.id
                w.byte(Tag.shown.rawValue)
                withUnsafeBytes(of: p.id.uuid) { w.data.append(contentsOf: $0) }
                w.text(version == p.version ? "" : p.version)
                version = p.version
                w.date(p.date)
                w.flag(p.day != nil)
                if let day = p.day { w.day(day) }
                w.int(try code(q.entry.id))
                w.int(Self.modes.firstIndex(of: q.mode)!)
                w.flag(q.direction == .englishToChinese)
                w.int(q.options.count)
                for option in q.options { w.int(try code(option.id)) }
                w.int(p.delaySeconds)
                w.int(p.delayExperimentVersion ?? 0)
                w.flag(p.delayObservationClosed)
                w.flag(p.extra)
                w.flag(p.retry)
                w.flag(p.reason?.contains("查詢") == true)
                w.flag(p.duration != nil)
                if let d = p.duration {
                    w.flag(d.first)
                    w.int(Self.displays.firstIndex(of: d.display)!)
                    w.int(d.promptLength)
                    w.int(d.answerLength)
                    w.number(d.seed)
                    w.number(d.seconds)
                }
            case .activity(let day, let seconds, let extra):
                w.byte(Tag.activity.rawValue)
                w.day(day)
                w.seconds(seconds)
                w.flag(extra)
            case .slice(let s):
                w.byte(Tag.slice.rawValue)
                w.day(s.day)
                w.int(Self.phases.firstIndex(of: s.phase)!)
                w.seconds(s.seconds)
                w.flag(s.uncertain)
            case .revealed(_, let r):
                w.byte(Tag.revealed.rawValue)
                w.date(r.date)
                w.flag(r.manual)
            case .phase(_, let phase, let date):
                w.byte(Tag.phase.rawValue)
                w.int(Self.phases.firstIndex(of: phase)!)
                w.date(date)
            case .resumedAnswer(_, let date):
                w.byte(Tag.resumedAnswer.rawValue)
                w.date(date)
            case .recognized(_, let option, _, let date, let e):
                w.byte(Tag.recognized.rawValue)
                if let question {
                    guard let position = question.exercise.options.firstIndex(where: { $0.id == option }) else { throw Self.corrupt }
                    w.int(position)
                } else {
                    w.int(try code(option))
                }
                w.date(date)
                w.day(e.day)
                w.flag(e.presentedAt != question?.date)
                if e.presentedAt != question?.date { w.number(e.presentedAt.timeIntervalSinceReferenceDate) }
                w.int(e.version)
                w.int(e.scopeCount ?? -1)
                w.flag(e.eligible)
                switch e.reviewGap {
                case nil: w.byte(0)
                case .revealed: w.byte(1)
                case .tooSoon: w.byte(2)
                case .short: w.byte(3)
                case .days(let days): w.byte(4); w.number(days)
                }
                w.int(e.daysLeft ?? -1)
                w.number(e.budget)
                w.flag(e.spacedAtPresentation)
                w.flag(e.load != nil)
                if let load = e.load { w.number(load) }
                w.flag(e.independentDelayProbe)
            case .rated(_, let familiar, let gap, let date, let day):
                w.byte(Tag.rated.rawValue)
                w.flag(familiar)
                w.int(gap ?? 0)
                w.date(date)
                w.day(day)
                question = nil
                attempt = nil
            case .advanced(_, let date, let day):
                w.byte(Tag.advanced.rawValue)
                w.date(date)
                w.day(day)
                question = nil
                attempt = nil
            default: throw Self.corrupt
            }
        }
        return try Self.pack(w.data)
    }

    mutating func encode(_ events: [StudyEvent]) throws -> Data {
        let count = senses.count
        do {
            let data = try encodePage(events)
            let decoded = try Self.decode(data, senses: senses, decoder: JSONDecoder())
            guard decoded.count == events.count, zip(events, decoded).allSatisfy(Self.sameReplay) else {
                throw Self.corrupt
            }
            return data
        } catch {
            for id in senses[count...] { codes.removeValue(forKey: id) }
            senses.removeLast(senses.count - count)
            throw error
        }
    }

    // Old attempts drop text, report details and the snapshot used to draw
    // the next question. Compare each field the historical replay consumes.
    private static func sameReplay(_ source: StudyEvent, _ decoded: StudyEvent) -> Bool {
        switch (source, decoded) {
        case (.shown(let a), .shown(let b)):
            return a.id == b.id && a.version == b.version && a.date == b.date && a.day == b.day
                && a.exercise.entry.id == b.exercise.entry.id && a.exercise.mode == b.exercise.mode
                && a.exercise.direction == b.exercise.direction
                && a.exercise.options.elementsEqual(b.exercise.options, by: { $0.id == $1.id })
                && a.delaySeconds == b.delaySeconds && a.delayExperimentVersion == b.delayExperimentVersion
                && a.delayObservationClosed == b.delayObservationClosed && a.extra == b.extra && a.retry == b.retry
                && (a.reason?.contains("查詢") == true) == (b.reason?.contains("查詢") == true)
                && sameDuration(a.duration, b.duration)
        case (.activity(let a, let s, let e), .activity(let b, let t, let f)):
            return a == b && s == t && e == f
        case (.slice(let a), .slice(let b)): return a == b
        case (.revealed(let i, let a), .revealed(let j, let b)): return i == j && a == b
        case (.phase(let i, let a, let x), .phase(let j, let b, let y)): return i == j && a == b && x == y
        case (.resumedAnswer(let i, let a), .resumedAnswer(let j, let b)): return i == j && a == b
        case (.recognized(let i, let a, _, let x, let e), .recognized(let j, let b, _, let y, let f)):
            return i == j && a == b && x == y && e == f
        case (.rated(let i, let a, let g, let x, let d), .rated(let j, let b, let h, let y, let e)):
            return i == j && a == b && g == h && x == y && d == e
        case (.advanced(let i, let a, let d), .advanced(let j, let b, let e)):
            return i == j && a == b && d == e
        default: return false
        }
    }

    private static func sameDuration(_ source: DurationEstimate?, _ decoded: DurationEstimate?) -> Bool {
        guard let source, let decoded else { return source == decoded }
        return source.entryID == decoded.entryID && source.mode == decoded.mode && source.direction == decoded.direction
            && source.first == decoded.first && source.display == decoded.display
            && source.promptLength == decoded.promptLength && source.answerLength == decoded.answerLength
            && source.seed == decoded.seed && source.seconds == decoded.seconds
    }

    static func decode(_ data: Data, senses: [String], decoder: JSONDecoder) throws -> [StudyEvent] {
        guard packed(data) else { return [try decoder.decode(StudyEvent.self, from: data)] }
        let bytes = try unpack(data)
        var r = Reader(data: bytes)
        if bytes.first == 0 {
            _ = try r.byte()
            func order() throws -> [String] {
                let n = try r.int()
                guard (0...min(bytes.count - r.offset, senses.count)).contains(n) else { throw corrupt }
                return try (0..<n).map { _ in try r.item(senses) }
            }
            let fixed = try order(), candidate = try order()
            var seen = Set<String>()
            let ids = (fixed + candidate).filter { seen.insert($0).inserted }
            let forward = try ids.map { _ in try r.number() }
            var ratios: [String: RetentionPlan.Ratios] = [:]
            for (id, value) in zip(ids, forward) { ratios[id] = try .init(forward: value, reverse: r.number()) }
            let event = try decoder.decode(StudyEvent.self, from: bytes.dropFirst(r.offset))
            guard case .planned(let day, nil, let count, nil, let load, var comparison?, let keep, let open) = event else {
                throw corrupt
            }
            comparison.restoreOrders(fixed: fixed, candidate: candidate, ratios: ratios)
            return [.planned(day: day, order: nil, target: count, load: load, comparison: comparison, keepProgress: keep, open: open)]
        }
        var version = ""
        var question: Presentation?
        var attempt: UUID?
        var result: [StudyEvent] = []
        func word() throws -> StudyWord {
            // Replay uses identity alone; a withdrawn or split sense may
            // have no corresponding word in the installed dictionary.
            StudyWord(id: try r.item(senses), word: "", aliases: [], partOfSpeech: "", meaning: "", example: "", translation: "")
        }
        while r.offset < bytes.count {
            guard result.count < 4096, let tag = Tag(rawValue: try r.byte()) else { throw corrupt }
            if tag == .reference {
                attempt = UUID(uuid: try r.read(uuid_t.self))
                question = nil
                continue
            }
            if tag == .activity {
                result.append(try .activity(day: r.day(), seconds: r.seconds(), extra: r.flag() == true))
                continue
            }
            if tag == .shown {
                guard question == nil else { throw corrupt }
                let id = UUID(uuid: try r.read(uuid_t.self))
                let change = try r.text()
                if !change.isEmpty { version = change }
                let date = try r.date()
                let day = try r.flag() == true ? try r.day() : nil
                let entry = try word()
                let mode = try r.item(modes)
                let direction: Exercise.Direction = try r.flag() == true ? .englishToChinese : .chineseToEnglish
                let count = try r.int()
                guard (0...8).contains(count) else { throw corrupt }
                let q = try Exercise(entry: entry, mode: mode, direction: direction, options: (0..<count).map { _ in try word() })
                let delay = try r.int(), experiment = try r.int()
                var p = Presentation(id: id, exercise: q, version: version, date: date, delaySeconds: delay,
                                     delayExperimentVersion: experiment == 0 ? nil : experiment, day: day)
                p.delayObservationClosed = try r.flag()
                p.extra = try r.flag()
                p.retry = try r.flag() == true
                if try r.flag() == true { p.reason = "查詢" }
                if try r.flag() == true {
                    p.duration = try DurationEstimate(version: 2, entryID: entry.id, mode: mode, direction: direction,
                                                      first: r.flag() == true, display: r.item(displays),
                                                      promptLength: r.int(), answerLength: r.int(), exampleLength: 0,
                                                      delay: delay, feedbackMS: 0, seed: r.number(), seconds: r.number(),
                                                      remediationSeconds: 0)
                }
                result.append(.shown(p))
                question = p
                attempt = id
                continue
            }
            guard let id = attempt else { throw corrupt }
            switch tag {
            case .slice:
                result.append(try .slice(TimeSlice(id: id, day: r.day(), phase: r.item(phases),
                                                   seconds: r.seconds(), uncertain: r.flag() == true)))
            case .revealed:
                result.append(try .revealed(id, Reveal(date: r.date(), manual: r.flag() == true)))
            case .phase:
                result.append(try .phase(id, r.item(phases), r.date()))
            case .resumedAnswer:
                result.append(try .resumedAnswer(id, r.date()))
            case .recognized:
                let option = try question.map { try r.item($0.exercise.options).id } ?? r.item(senses)
                let date = try r.date(), day = try r.day()
                let presented = try r.flag() == true ? try r.instant() : question?.date
                guard let presented else { throw corrupt }
                let version = try r.int(), scope = try r.int()
                let eligible = try r.flag() == true
                let gap: ReviewGap? = switch try r.byte() {
                case 0: nil
                case 1: .revealed
                case 2: .tooSoon
                case 3: .short
                case 4: .days(try r.number())
                default: throw corrupt
                }
                let daysLeft = try r.int()
                let evidence = try ReviewEvidence(version: version, day: day, presentedAt: presented,
                    scopeCount: scope == -1 ? nil : scope, eligible: eligible, reviewGap: gap,
                    daysLeft: daysLeft == -1 ? nil : daysLeft, budget: r.number(), spacedAtPresentation: r.flag(),
                    load: r.flag() == true ? r.number() : nil, independentDelayProbe: r.flag())
                result.append(.recognized(id, optionID: option, choice: "", date, evidence: evidence))
            case .rated:
                let familiar = try r.flag() == true, gap = try r.int()
                result.append(try .rated(id, familiar: familiar, gap: gap == 0 ? nil : gap, r.date(), day: r.day()))
                question = nil
                attempt = nil
            case .advanced:
                result.append(try .advanced(id, r.date(), day: r.day()))
                question = nil
                attempt = nil
            case .shown, .activity, .reference: throw corrupt
            }
        }
        return result
    }

    private mutating func encodePlan(_ event: StudyEvent) throws -> Data? {
        let count = senses.count
        if let data = try? encodePlanPage(event) { return data }
        for id in senses[count...] { codes.removeValue(forKey: id) }
        senses.removeLast(senses.count - count)
        return nil
    }

    private mutating func encodePlanPage(_ event: StudyEvent) throws -> Data? {
        guard case .planned(let day, nil, let count, nil, let load, let original?, let keep, let open) = event else { return nil }
        var comparison = original
        let (fixed, candidate, ratios) = comparison.takeOrders()
        var seen = Set<String>()
        let ids = (fixed + candidate).filter { seen.insert($0).inserted }
        guard ids.count == ratios.count, ids.allSatisfy({ ratios[$0] != nil }),
              fixed.count <= ids.count, candidate.count <= ids.count else { return nil }
        var w = Writer()
        w.byte(0)
        for order in [fixed, candidate] {
            w.int(order.count)
            for id in order { w.int(try code(id)) }
        }
        for id in ids { w.number(ratios[id]!.forward) }
        for id in ids { w.number(ratios[id]!.reverse) }
        let header = StudyEvent.planned(day: day, order: nil, target: count, load: load,
                                        comparison: comparison, keepProgress: keep, open: open)
        w.data.append(try JSONEncoder().encode(header))
        let data = try Self.pack(w.data)
        guard case .planned(let saved, nil, let target, nil, let replayLoad, let restored, let keepProgress, let prompt) =
                try Self.decode(data, senses: senses, decoder: JSONDecoder()).first,
              saved == day, target == count, replayLoad == load, restored == original, keepProgress == keep, prompt == open
        else { throw Self.corrupt }
        return data
    }

    static func replace(_ db: OpaquePointer, id: Int64, data: Data, retiringExtraRound: Bool = false) throws {
        let sql = retiringExtraRound ? "UPDATE events SET data = ?, boundary = NULL WHERE id = ?"
                                     : "UPDATE events SET data = ? WHERE id = ?"
        try withStatement(db, sql: sql) { row in
            try data.withUnsafeBytes { bytes in
                defer { sqlite3_clear_bindings(row) }
                try check(sqlite3_bind_blob64(row, 1, bytes.baseAddress, UInt64(bytes.count), nil), expected: SQLITE_OK, database: db)
                try check(sqlite3_bind_int64(row, 2, id), expected: SQLITE_OK, database: db)
                try check(sqlite3_step(row), expected: SQLITE_DONE, database: db)
            }
        }
    }

    // Replay still needs to recognize presentations from the round as extra.
    // Only the current round's order can be consulted for the next question.
    static func retireExtraRounds(_ db: OpaquePointer, keepingLatest: Bool) throws {
        let decoder = JSONDecoder()
        let rounds = try withStatement(db, sql: """
            SELECT id, data FROM events
            WHERE boundary = 2
            ORDER BY id DESC LIMIT -1 OFFSET ?
            """) { row in
            try check(sqlite3_bind_int(row, 1, keepingLatest ? 1 : 0), expected: SQLITE_OK, database: db)
            var rounds: [(Int64, StudyDay, Double)] = []
            while true {
                let status = sqlite3_step(row)
                if status == SQLITE_DONE { return rounds }
                try check(status, expected: SQLITE_ROW, database: db)
                guard let blob = sqlite3_column_blob(row, 1),
                      case .extraRound(let day, _, let elapsed) = try decoder.decode(StudyEvent.self, from:
                        Data(bytes: blob, count: Int(sqlite3_column_bytes(row, 1)))) else { throw corrupt }
                rounds.append((sqlite3_column_int64(row, 0), day, elapsed))
            }
        }
        for (id, day, elapsed) in rounds {
            let data = try JSONEncoder().encode(StudyEvent.retiredExtraRound(day, elapsed: elapsed))
            guard case .retiredExtraRound(let saved, let spent) = try decoder.decode(StudyEvent.self, from: data),
                  saved == day, spent == elapsed else { throw corrupt }
            try replace(db, id: id, data: data, retiringExtraRound: true)
        }
    }

    // The writer already tags new rounds by type; legacy rows need the same
    // tag so routine retirement can use an index without parsing the log.
    static func rewriteLegacyEvents(_ db: OpaquePointer, compactExams: Bool) throws {
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        var scopes: [UUID: [ExamItem]] = [:]
        var replacements: [(Int64, Data)] = []
        var extraRounds: [Int64] = []
        try withStatement(db, sql: "SELECT id, data FROM events ORDER BY id") { row in
            while true {
                let status = sqlite3_step(row)
                if status == SQLITE_DONE { break }
                try check(status, expected: SQLITE_ROW, database: db)
                guard let blob = sqlite3_column_blob(row, 1) else { throw corrupt }
                let data = Data(bytes: blob, count: Int(sqlite3_column_bytes(row, 1)))
                if packed(data) { continue } // Packed pages cannot contain exams or round markers.
                switch try decoder.decode(StudyEvent.self, from: data) {
                case .extraRound:
                    extraRounds.append(sqlite3_column_int64(row, 0))
                case .exam(let exam) where compactExams:
                    if let delta = try StudyExamRevision.smallerEncoding(of: exam, previous: scopes[exam.id], than: data,
                                                                         encoder: encoder) {
                        replacements.append((sqlite3_column_int64(row, 0), delta))
                    }
                    scopes[exam.id] = exam.items
                case .examRevision(let revision) where compactExams:
                    scopes[revision.id] = try revision.resolving(in: scopes).items
                case .removeExam(let id) where compactExams:
                    scopes.removeValue(forKey: id)
                default: break
                }
            }
        }
        for (id, data) in replacements { try replace(db, id: id, data: data) }
        try withStatement(db, sql: "UPDATE events SET boundary = 2 WHERE id = ? AND boundary IS NOT 2") { row in
            for id in extraRounds {
                try check(sqlite3_bind_int64(row, 1, id), expected: SQLITE_OK, database: db)
                try check(sqlite3_step(row), expected: SQLITE_DONE, database: db)
                try check(sqlite3_reset(row), expected: SQLITE_OK, database: db)
            }
        }
    }

    // Only the latest marker is used to compare with the installed catalog.
    // Older markers still close the original presentation at the same time.
    static func retireEdition(_ db: OpaquePointer, id: Int64, edition: StudyEdition, date: Date) throws {
        var retired = edition
        retired.corrections = []
        let data = try JSONEncoder().encode(StudyEvent.edition(retired, date))
        try replace(db, id: id, data: data)
    }

    static func retireEditions(_ db: OpaquePointer) throws {
        let decoder = JSONDecoder()
        let editions = try withStatement(db, sql: """
            SELECT id, data FROM events WHERE boundary = 1 ORDER BY id DESC LIMIT -1 OFFSET 1
            """) { row in
            var editions: [(Int64, StudyEdition, Date)] = []
            while true {
                let status = sqlite3_step(row)
                if status == SQLITE_DONE { return editions }
                try check(status, expected: SQLITE_ROW, database: db)
                guard let blob = sqlite3_column_blob(row, 1),
                      case .edition(let edition, let date) = try decoder.decode(StudyEvent.self, from:
                        Data(bytes: blob, count: Int(sqlite3_column_bytes(row, 1)))) else { throw corrupt }
                if !edition.corrections.isEmpty { editions.append((sqlite3_column_int64(row, 0), edition, date)) }
            }
        }
        for (id, edition, date) in editions { try retireEdition(db, id: id, edition: edition, date: date) }
    }

    // The marker is visible only inside the write transaction. Rollback
    // removes it if any of the replacements fail.
    static func preservingCheckpoint(_ db: OpaquePointer, _ body: (Int64?) throws -> Void) throws {
        let checkpoint = try withStatement(db, sql: """
            INSERT INTO compacting_history SELECT event FROM study_checkpoint WHERE id = 1
            RETURNING through
            """) { row -> Int64? in
            let status = sqlite3_step(row)
            if status == SQLITE_DONE { return nil }
            try check(status, expected: SQLITE_ROW, database: db)
            let event = sqlite3_column_int64(row, 0)
            try check(sqlite3_step(row), expected: SQLITE_DONE, database: db)
            return event
        }
        try body(checkpoint)
        if checkpoint != nil {
            try check(sqlite3_exec(db, "DELETE FROM compacting_history", nil, nil, nil), expected: SQLITE_OK, database: db)
        }
    }

    /// Run inside the writer's transaction. Only replace contiguous, completed
    /// questions; never move a lookup, edition marker or current plan in time.
    static func compactionPosition(_ db: OpaquePointer) throws -> (event: Int64, step: Int) {
        try withStatement(db, sql: "SELECT event, step FROM study_compaction WHERE id = 1") { row in
            let status = sqlite3_step(row)
            if status == SQLITE_DONE { return (0, 0) }
            try check(status, expected: SQLITE_ROW, database: db)
            return (sqlite3_column_int64(row, 0), Int(sqlite3_column_int64(row, 1)))
        }
    }

    static func compact(_ db: OpaquePointer, keeping recent: Set<UUID>, snapshot: MemorySnapshot?, step: Int) throws {
        try preservingCheckpoint(db) { checkpoint in
            try compact(db, keeping: recent, snapshot: snapshot, checkpoint: checkpoint, step: step)
        }
    }

    private static func compact(_ db: OpaquePointer, keeping recent: Set<UUID>, snapshot: MemorySnapshot?,
                                checkpoint: Int64?, step: Int) throws {
        let start = try compactionPosition(db).event
        let decoder = JSONDecoder()
        var history = try StudyHistory(senses: readSenses(db))
        let saved = history.senses.count
        var group: [(first: Int64, last: Int64, events: [StudyEvent])] = []
        var eventCount = 0
        var pending: [StudyEvent] = []
        var pendingStart: Int64 = 0
        var pendingEnd: Int64 = 0
        var open: UUID?
        var newest: (Int64, Presentation)?
        var precedingSnapshot: MemorySnapshot?

        func write(_ attempts: Range<Int>) throws {
            guard !attempts.isEmpty else { return }
            guard let data = try? history.encode(group[attempts].flatMap(\.events)) else {
                // Split at attempt boundaries. An unrepresentable attempt
                // stays in its original rows; its neighbors can still pack.
                if attempts.count > 1 {
                    let middle = attempts.lowerBound + attempts.count / 2
                    try write(attempts.lowerBound..<middle)
                    try write(middle..<attempts.upperBound)
                }
                return
            }
            try replace(db, id: group[attempts.upperBound - 1].last, data: data)
            try withStatement(db, sql: "DELETE FROM events WHERE id >= ? AND id < ?") { row in
                try check(sqlite3_bind_int64(row, 1, group[attempts.lowerBound].first), expected: SQLITE_OK, database: db)
                try check(sqlite3_bind_int64(row, 2, group[attempts.upperBound - 1].last), expected: SQLITE_OK, database: db)
                try check(sqlite3_step(row), expected: SQLITE_DONE, database: db)
            }
        }
        func flush() throws {
            try write(group.indices)
            group.removeAll(keepingCapacity: true)
            eventCount = 0
        }
        func finish(_ id: Int64) throws {
            if eventCount + pending.count > 1024 { try flush() }
            group.append((pendingStart, id, pending))
            eventCount += pending.count
            pending.removeAll(keepingCapacity: true)
            open = nil
        }
        func barrier() throws {
            if !pending.isEmpty { try finish(pendingEnd) }
            try flush()
        }
        func consume(_ id: Int64, _ raw: StudyEvent?) throws {
            guard let event = raw else { try barrier(); return }
            if pending.count >= 1024 { try barrier() }
            switch event {
            case .activity:
                if pending.isEmpty { pendingStart = id }
                pendingEnd = id
                pending.append(event)
                if open == nil { try finish(id) }
            case .shown(let p):
                if open != nil { try barrier() }
                pendingStart = id
                pendingEnd = id
                open = p.id
                pending.append(event)
            case .planned(_, nil, _, nil, _, .some, _, _):
                try barrier()
                if let data = try history.encodePlan(event) { try replace(db, id: id, data: data) }
            default:
                if let attempt = event.attemptID {
                    if open != attempt {
                        try barrier()
                        pendingStart = id
                        open = attempt
                    }
                    pendingEnd = id
                    pending.append(event)
                    switch event {
                    case .rated, .advanced: try finish(id)
                    default: break
                    }
                } else {
                    try barrier()
                }
            }
            if id == checkpoint { try barrier() }
        }

        func visit(after start: Int64, through end: Int64, _ body: (Int64, StudyEvent?) throws -> Void) throws {
            var cursor = start
            while cursor < end {
                let rows = try withStatement(db, sql: """
                    SELECT id, data FROM events WHERE id > ? AND id <= ? ORDER BY id LIMIT 1024
                    """) { row in
                    try check(sqlite3_bind_int64(row, 1, cursor), expected: SQLITE_OK, database: db)
                    try check(sqlite3_bind_int64(row, 2, end), expected: SQLITE_OK, database: db)
                    var rows: [(Int64, StudyEvent?)] = []
                    while true {
                        let status = sqlite3_step(row)
                        if status == SQLITE_DONE { return rows }
                        try check(status, expected: SQLITE_ROW, database: db)
                        guard let blob = sqlite3_column_blob(row, 1) else { throw corrupt }
                        let data = Data(bytes: blob, count: Int(sqlite3_column_bytes(row, 1)))
                        let event = try packed(data) ? nil : decoder.decode(StudyEvent.self, from: data)
                        rows.append((sqlite3_column_int64(row, 0), event))
                    }
                }
                guard let last = rows.last else { break }
                cursor = last.0
                for (id, event) in rows { try body(id, event) }
            }
        }

        // Revisit the entire attempt, including timing and submission, when
        // the recent report window moves past it.
        let displaced = try withStatement(db, sql: """
            SELECT d.first, d.last, e.data FROM study_deferred_attempts d JOIN events e ON e.id = d.first
            ORDER BY d.first
            """) { row in
            var ranges: [(Int64, Int64)] = []
            while true {
                let status = sqlite3_step(row)
                if status == SQLITE_DONE { return ranges }
                try check(status, expected: SQLITE_ROW, database: db)
                guard let blob = sqlite3_column_blob(row, 2),
                      case .shown(let shown) = try decoder.decode(StudyEvent.self, from:
                        Data(bytes: blob, count: Int(sqlite3_column_bytes(row, 2)))) else { throw corrupt }
                if !recent.contains(shown.id) {
                    ranges.append((sqlite3_column_int64(row, 0), sqlite3_column_int64(row, 1)))
                }
            }
        }
        for (first, last) in displaced {
            try visit(after: first - 1, through: last, consume)
            try barrier()
            try withStatement(db, sql: "DELETE FROM study_deferred_attempts WHERE first = ?") { row in
                try check(sqlite3_bind_int64(row, 1, first), expected: SQLITE_OK, database: db)
                try check(sqlite3_step(row), expected: SQLITE_DONE, database: db)
            }
        }

        // Hold back the newest raw prompt: it owns the next random draw
        // and the live snapshot chain. A restored backup may mix packed
        // pages and raw rows, so a packed page is also a boundary.
        var tail: [(Int64, StudyEvent?)] = []
        try visit(after: start, through: .max) { id, event in
            let shown: Presentation? = if case .shown(let p) = event { p } else { nil }
            if shown != nil || event == nil {
                if let (first, prior) = newest, let last = tail.last?.0 {
                    if recent.contains(prior.id) {
                        try barrier()
                        try withStatement(db, sql: "INSERT INTO study_deferred_attempts VALUES (?, ?)") { row in
                            try check(sqlite3_bind_int64(row, 1, first), expected: SQLITE_OK, database: db)
                            try check(sqlite3_bind_int64(row, 2, last), expected: SQLITE_OK, database: db)
                            try check(sqlite3_step(row), expected: SQLITE_DONE, database: db)
                        }
                    } else {
                        for (key, value) in tail { try consume(key, value) }
                    }
                }
                tail.removeAll(keepingCapacity: true)
                newest = shown.map { (id, $0) }
                if let shown, shown.inheritsSnapshot != true { precedingSnapshot = shown.snapshot }
            }
            if newest == nil { try consume(id, event) }
            else { tail.append((id, event)) }
        }
        try barrier()
        if let (id, original) = newest, original.inheritsSnapshot == true {
            var p = original
            p.snapshot = snapshot ?? precedingSnapshot
            p.inheritsSnapshot = nil
            try replace(db, id: id, data: JSONEncoder().encode(StudyEvent.shown(p)))
        }
        try history.saveSenses(db, from: saved)
        try withStatement(db, sql: "INSERT OR REPLACE INTO study_compaction VALUES (1, ?, ?)") { row in
            try check(sqlite3_bind_int64(row, 1, newest.map { $0.0 - 1 } ?? start), expected: SQLITE_OK, database: db)
            try check(sqlite3_bind_int64(row, 2, Int64(step)), expected: SQLITE_OK, database: db)
            try check(sqlite3_step(row), expected: SQLITE_DONE, database: db)
        }
    }
}
