import Foundation
import SmartRingKit

/// Separate, protected local archive. Nothing advances to queued until durable Hub
/// admission succeeds. A crash between admission and save retries the same envelope.
///
/// Memory holds every entry; the file holds one row per entry, and a change writes only the
/// rows it touches. One JSON document used to hold them all, so each ring category read and
/// each admitted batch wrote the whole archive again: 8.9 MB, 5 to 12 times per sync.
actor SmartRingStore {
    private struct Entry {
        /// Row number; storage order.
        let seq: Int64
        let sample: SmartRingSample
        /// Kept with the entry: it hashes the record, and every merge compares all of them.
        let readingKey: String
        let capturedAt: Date
        var queued: Bool
        var availableAt: Date?
    }
    struct Counts { let stored: Int; let pending: Int; let held: Int }
    enum Failure: Error, LocalizedError {
        case archiveFull
        var errorDescription: String? { "Ring archive is full. Existing records were preserved." }
    }

    private let file: SQLiteFile
    private var entries: [Entry] = []
    private let capacity: Int
    private var frozenBatch: Set<Int64> = []
    /// Older readings are kept but not sent. The first saved reading fixes it; until then it
    /// moves with the clock, because the store can stay open for days before a sync succeeds.
    private var uploadFloor: Date { savedUploadFloor ?? newUploadFloor() }
    private var savedUploadFloor: Date?
    private let newUploadFloor: @Sendable () -> Date

    /// Duplicate protection for a reading whose full entry was pruned.
    struct Identity: Codable {
        let uuid: String
        let readingKey: String
        let end: Date
    }

    /// Ring history is not re-sent beyond this age; older identities are not needed.
    private static let identityHorizon: TimeInterval = 14 * 86400
    private var pruned: [Identity] = []

    /// The JSON document earlier builds kept.
    private struct LegacyArchive: Decodable {
        struct Entry: Decodable {
            let sample: SmartRingSample
            let capturedAt: Date
            let queued: Bool
            let availableAt: Date?
        }
        let entries: [Entry]
        let frozenBatch: [String]
        let uploadFloor: Date
        let pruned: [Identity]?
    }

    /// - Parameters:
    ///   - url: in a folder of its own, which is kept out of device backups as a whole: the
    ///     journal beside the file holds readings too.
    ///   - legacyArchive: read once, into a store that holds nothing yet, and left in place. If
    ///     it cannot be read nothing is stored, so the next open tries again.
    init(url: URL, legacyArchive: URL? = nil, capacity: Int = 10_000,
         uploadFloor: @autoclosure @escaping @Sendable () -> Date = Date().addingTimeInterval(-14 * 86400)) throws {
        self.capacity = capacity
        newUploadFloor = uploadFloor
        var folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var backup = URLResourceValues()
        backup.isExcludedFromBackup = true
        try folder.setResourceValues(backup)
        let file = try SQLiteFile(url: url)
        self.file = file
        savedUploadFloor = try file.transaction {
            // No index on the entries: rows are addressed by number and duplicates are found in
            // memory, so an insert appends to one page instead of also touching a random one.
            try file.run("CREATE TABLE IF NOT EXISTS ring_entries (seq INTEGER PRIMARY KEY, sample BLOB NOT NULL, reading_key TEXT NOT NULL, captured_at REAL NOT NULL, available_at REAL, queued INTEGER NOT NULL, frozen INTEGER NOT NULL)")
            try file.run("CREATE TABLE IF NOT EXISTS ring_pruned (uuid TEXT NOT NULL, reading_key TEXT NOT NULL, ended_at REAL NOT NULL)")
            // One row, written with the first readings: from then on the upload boundary stands
            // and the earlier archive is not read again.
            try file.run("CREATE TABLE IF NOT EXISTS ring_archive (upload_floor REAL NOT NULL)")
            if let saved = try file.rows("SELECT upload_floor FROM ring_archive", read: { $0.date(0) }).first {
                return saved
            }
            guard let legacyArchive, FileManager.default.fileExists(atPath: legacyArchive.path) else {
                return nil
            }
            let legacy = try JSONDecoder().decode(LegacyArchive.self, from: Data(contentsOf: legacyArchive))
            let frozen = Set(legacy.frozenBatch)
            for (index, old) in legacy.entries.enumerated() {
                try Self.insert(Entry(seq: Int64(index) + 1, sample: old.sample, readingKey: old.sample.readingKey,
                                      capturedAt: old.capturedAt, queued: old.queued, availableAt: old.availableAt),
                                frozen: frozen.contains(old.sample.uuid), into: file)
            }
            for identity in legacy.pruned ?? [] { try Self.insert(identity, into: file) }
            try Self.fixUploadFloor(legacy.uploadFloor, in: file)
            return legacy.uploadFloor
        }

        let decoder = JSONDecoder()
        for (entry, frozen) in try file.rows("SELECT seq, sample, reading_key, captured_at, available_at, queued, frozen FROM ring_entries ORDER BY seq", read: { row in
            (Entry(seq: row.int(0), sample: try decoder.decode(SmartRingSample.self, from: row.blob(1)),
                   readingKey: row.text(2), capturedAt: row.date(3), queued: row.int(5) != 0,
                   availableAt: row.isNull(4) ? nil : row.date(4)), row.int(6) != 0)
        }) {
            entries.append(entry)
            if frozen { frozenBatch.insert(entry.seq) }
        }
        pruned = try file.rows("SELECT uuid, reading_key, ended_at FROM ring_pruned") {
            Identity(uuid: $0.text(0), readingKey: $0.text(1), end: $0.date(2))
        }
    }

    private static let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    static var defaultURL: URL { support.appendingPathComponent("smart-ring-history/history.sqlite") }
    static var legacyArchiveURL: URL { support.appendingPathComponent("smart-ring-history.json") }

    private static func fixUploadFloor(_ floor: Date, in file: SQLiteFile) throws {
        try file.run("INSERT INTO ring_archive(upload_floor) SELECT ? WHERE NOT EXISTS (SELECT 1 FROM ring_archive)",
                     [.date(floor)])
    }

    private static func insert(_ entry: Entry, frozen: Bool = false, into file: SQLiteFile) throws {
        try file.run("INSERT INTO ring_entries(seq,sample,reading_key,captured_at,available_at,queued,frozen) VALUES(?,?,?,?,?,?,?)",
            [.int(entry.seq), .blob(try JSONEncoder().encode(entry.sample)), .text(entry.readingKey),
             .date(entry.capturedAt), entry.availableAt.map { .date($0) } ?? .null,
             .int(entry.queued ? 1 : 0), .int(frozen ? 1 : 0)])
    }

    private static func insert(_ identity: Identity, into file: SQLiteFile) throws {
        try file.run("INSERT INTO ring_pruned(uuid,reading_key,ended_at) VALUES(?,?,?)",
                     [.text(identity.uuid), .text(identity.readingKey), .date(identity.end)])
    }

    func counts() -> Counts {
        Counts(stored: entries.count, pending: entries.filter { !$0.queued }.count,
               held: entries.filter { !$0.queued && $0.sample.end < uploadFloor }.count)
    }

    func samplesForHealthSnapshot() -> [SmartRingSample] {
        entries.filter { $0.sample.end >= uploadFloor }.map {
            var sample = $0.sample
            sample.capturedAt = $0.capturedAt
            sample.availableAt = $0.availableAt
            return sample
        }
    }

    func inRetentionWindow(_ samples: [SmartRingSample]) -> [SmartRingSample] {
        samples.filter { $0.end >= uploadFloor }
    }

    func resumeHint(command: UInt8, deviceID: String, firmware: String, timeZone: String) -> RingTimestamp? {
        guard [0x55, 0x56, 0x62].contains(command) else { return nil }
        let type = command == 0x56 ? "smart_ring.hrv_history" : "smart_ring.sensor.\(command)"
        // The ring clock has no zone: resume by its own wall time, whatever zone the
        // stored samples were interpreted in, so a zone change does not re-read history.
        let utc = TimeZone(identifier: "UTC")!
        let samples = entries.map(\.sample).filter {
            $0.type == type && $0.ring.deviceID == deviceID && $0.ring.firmware == firmware
        }.sorted { ($0.ring.deviceTime.date(in: utc) ?? $0.start) > ($1.ring.deviceTime.date(in: utc) ?? $1.start) }
        // Retain one overlapping anchor; this is not an arbitrary cutoff or a receipt cursor.
        return samples.dropFirst().first?.ring.deviceTime
    }

    @discardableResult
    func merge(_ samples: [SmartRingSample], capturedAt: Date, reservedSlots: Int = 0,
               availableAt: Date? = nil) throws -> Int {
        var known = Set(entries.map { $0.sample.uuid } + pruned.map(\.uuid))
        // A reading already stored under another clock zone is the same measurement:
        // do not store or send it again with a new uuid.
        var readings = Set(entries.map(\.readingKey) + pruned.map(\.readingKey))
        let fresh = samples.filter { known.insert($0.uuid).inserted && readings.insert($0.readingKey).inserted }
        var next = entries
        var dated: [Int64] = []
        if let availableAt {
            let receivedIDs = Set(samples.map(\.uuid))
            for index in next.indices where next[index].availableAt == nil && receivedIDs.contains(next[index].sample.uuid) {
                next[index].availableAt = availableAt
                dated.append(next[index].seq)
            }
        }
        // A repeated download that adds nothing is the usual case and writes nothing.
        guard !fresh.isEmpty || !dated.isEmpty else { return 0 }
        // Keep admitted identities too: a full ring download must not re-send old data.
        var identities = pruned
        let horizon = Date().addingTimeInterval(-Self.identityHorizon)
        var dropped: [Entry] = []
        if !fresh.isEmpty, next.count + fresh.count + reservedSlots > capacity {
            dropped = prune(&next, free: next.count + fresh.count + reservedSlots - capacity)
            identities.removeAll { $0.end < horizon }
            identities += dropped.map(Self.identity(of:))
        }
        guard fresh.isEmpty || next.count + fresh.count + reservedSlots <= capacity else { throw Failure.archiveFull }
        let firstSeq = (entries.last?.seq ?? 0) + 1
        let added = fresh.enumerated().map { offset, reading in
            var sample = reading; sample.availableAt = availableAt
            return Entry(seq: firstSeq + Int64(offset), sample: sample, readingKey: sample.readingKey,
                         capturedAt: capturedAt, queued: false, availableAt: availableAt)
        }
        let floor = uploadFloor
        try file.transaction {
            if let availableAt {
                for seq in dated {
                    try file.run("UPDATE ring_entries SET available_at=? WHERE seq=?", [.date(availableAt), .int(seq)])
                }
            }
            if !dropped.isEmpty { try file.run("DELETE FROM ring_pruned WHERE ended_at<?", [.date(horizon)]) }
            for entry in dropped {
                try file.run("DELETE FROM ring_entries WHERE seq=?", [.int(entry.seq)])
                try Self.insert(Self.identity(of: entry), into: file)
            }
            for entry in added { try Self.insert(entry, into: file) }
            try Self.fixUploadFloor(floor, in: file)
        }
        savedUploadFloor = floor
        entries = next + added
        pruned = identities
        return added.count
    }

    private static func identity(of entry: Entry) -> Identity {
        Identity(uuid: entry.sample.uuid, readingKey: entry.readingKey, end: entry.sample.end)
    }

    /// Frees room by dropping the oldest entries whose batch is durably admitted to the Hub
    /// outbox (`queued`; the outbox retains it until the Hub receipt). Unqueued and frozen
    /// entries are never dropped. Each dropped reading leaves a compact identity so a full
    /// ring re-download adds nothing; identities past the ring's history horizon expire.
    /// The two newest entries per stream stay so `resumeHint` keeps its overlapping anchor.
    private func prune(_ entries: inout [Entry], free: Int) -> [Entry] {
        var seen: [String: Int] = [:]
        var anchored = Set<Int64>()
        for entry in entries.sorted(by: { $0.sample.end > $1.sample.end }) {
            let key = entry.sample.type + "|" + entry.sample.ring.deviceID + "|" + entry.sample.ring.firmware
            seen[key, default: 0] += 1
            if seen[key]! <= 2 { anchored.insert(entry.seq) }
        }
        let doomed = entries.filter {
            $0.queued && !frozenBatch.contains($0.seq) && !anchored.contains($0.seq)
        }.sorted { $0.sample.end < $1.sample.end }.prefix(free)
        let gone = Set(doomed.map(\.seq))
        entries.removeAll { gone.contains($0.seq) }
        return Array(doomed)
    }

    /// The closure must return only after durable outbox admission, not on a disabled route.
    /// Caller serializes drain operations; a failed batch remains pending for the next pass.
    func drain(admit: (Data, String, Date) async throws -> Void) async throws {
        while true {
            try Task.checkCancellation()
            if frozenBatch.isEmpty {
                let ids = entries.filter { !$0.queued && $0.sample.end >= uploadFloor }.prefix(200).map(\.seq)
                guard !ids.isEmpty else { return }
                // Freeze membership before the first admission. A later read must not
                // grow the final partial batch and change its retry identity/body.
                try file.transaction {
                    for seq in ids { try file.run("UPDATE ring_entries SET frozen=1 WHERE seq=?", [.int(seq)]) }
                }
                frozenBatch = Set(ids)
            }
            let ids = frozenBatch
            let batch = entries.filter { ids.contains($0.seq) }
            guard !batch.isEmpty else { return }
            let items = try batch.map { try HubRawEvent.encoder.encode($0.sample) }
            let payload = HubRawEvent.sourcePayload(items: items, deleted: [])
            let identity = "ring-" + SmartRingSample.hash(payload)
            let occurredAt = batch[0].capturedAt
            try await admit(payload, identity, occurredAt)
            // New records may have arrived during admission. Only mark this exact batch.
            var next = entries
            for i in next.indices where ids.contains(next[i].seq) { next[i].queued = true }
            try file.transaction {
                for seq in ids { try file.run("UPDATE ring_entries SET queued=1, frozen=0 WHERE seq=?", [.int(seq)]) }
            }
            entries = next
            frozenBatch = []
        }
    }
}
