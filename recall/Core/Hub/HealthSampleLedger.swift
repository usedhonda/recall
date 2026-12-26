import Foundation

/// Decides what of a HealthKit change is news to Hub. A source that rewrites its data
/// deletes samples and saves the same values under new uuids; neither side of that is
/// sent. A deletion goes out only when Hub holds the sample and no same-content copy
/// remains in HealthKit. Pure value type: the caller saves it after the outbox accepts.
struct HealthSampleLedger: Codable, Equatable {
    fileprivate struct Entry: Codable, Equatable {
        var hubUUID: String
        var liveUUIDs: Set<String>
        var measuredAt: Date
    }

    fileprivate private(set) var entries: [String: Entry] = [:]
    private var keyByUUID: [String: String] = [:]

    init() {}

    fileprivate init(entries: [String: Entry]) {
        self.entries = entries
        for (key, entry) in entries { entry.liveUUIDs.forEach { keyByUUID[$0] = key } }
    }

    static func contentKey(_ sample: RawHealthSample) -> String {
        [sample.type, "\(sample.start.timeIntervalSince1970)", "\(sample.end.timeIntervalSince1970)",
         sample.value.map { "\($0)" } ?? "", sample.unit ?? "", sample.valueText ?? "",
         sample.sourceBundleId ?? "", sample.durationSeconds.map { "\($0)" } ?? ""].joined(separator: "|")
    }

    /// Items first: a rewrite in one page must find its new copy before the old one goes.
    mutating func news(items: [RawHealthSample], deleted: [String]) -> (items: [RawHealthSample], deleted: [String]) {
        var sendItems: [RawHealthSample] = []
        var sendDeleted: [String] = []
        for sample in items {
            let key = Self.contentKey(sample)
            keyByUUID[sample.uuid] = key
            if entries[key] != nil {
                entries[key]?.liveUUIDs.insert(sample.uuid)
            } else {
                entries[key] = Entry(hubUUID: sample.uuid, liveUUIDs: [sample.uuid], measuredAt: sample.end)
                sendItems.append(sample)
            }
        }
        for uuid in deleted {
            guard let key = keyByUUID.removeValue(forKey: uuid) else { continue }
            entries[key]?.liveUUIDs.remove(uuid)
            if entries[key]?.liveUUIDs.isEmpty == true, let hubUUID = entries[key]?.hubUUID {
                sendDeleted.append(hubUUID)
                entries[key] = nil
            }
        }
        return (sendItems, sendDeleted)
    }

    /// Hub keeps raw health 30 days from receipt; later rewrites of older data are not worth tracking.
    mutating func prune(before cutoff: Date) {
        for (key, entry) in entries where entry.measuredAt < cutoff {
            entry.liveUUIDs.forEach { keyByUUID[$0] = nil }
            entries[key] = nil
        }
    }
}

/// Keeps the ledger on disk, one row per entry, and writes only the rows a page touches. One
/// JSON document used to hold them all, so every page wrote the whole ledger again: 2.3 MB on
/// the phone for a single new sample (2026-12-26).
@MainActor
final class HealthSampleLedgerStore {
    private let file: SQLiteFile
    private(set) var ledger: HealthSampleLedger
    /// What the file holds, and under which row number.
    private var saved: HealthSampleLedger
    private var rowByKey: [String: Int64] = [:]
    private var nextRow: Int64 = 1

    static var defaultURL: URL { support.appendingPathComponent("health-sample-ledger.sqlite") }
    static var legacyURL: URL { support.appendingPathComponent("health-sample-ledger.json") }
    private static let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]

    /// Throws when the file, or the earlier JSON, cannot be read: starting empty would send
    /// every sample again and forget which deletions Hub is owed. JSON that is readable but not
    /// a ledger can never be recovered, so it alone starts empty.
    init(url: URL, legacy: URL? = nil) throws {
        file = try SQLiteFile(url: url)
        let file = file
        try file.transaction {
            // No index on the key: rows are addressed by number and looked up in memory, so an
            // insert appends to one page instead of also touching a random one.
            try file.run("CREATE TABLE IF NOT EXISTS health_ledger (seq INTEGER PRIMARY KEY, content_key TEXT NOT NULL, hub_uuid TEXT NOT NULL, live_uuids TEXT NOT NULL, measured_at REAL NOT NULL)")
            // One row once the JSON was taken over; from then on it is not read again.
            try file.run("CREATE TABLE IF NOT EXISTS health_ledger_import (done INTEGER NOT NULL)")
            guard try file.rows("SELECT done FROM health_ledger_import", read: { $0.int(0) }).isEmpty else { return }
            if let legacy, FileManager.default.fileExists(atPath: legacy.path) {
                let data = try Data(contentsOf: legacy)
                let old = (try? JSONDecoder().decode(HealthSampleLedger.self, from: data)) ?? HealthSampleLedger()
                for (index, pair) in old.entries.enumerated() {
                    try Self.insert(pair.key, pair.value, row: Int64(index) + 1, into: file)
                }
            }
            try file.run("INSERT INTO health_ledger_import(done) VALUES(1)")
        }
        var entries: [String: HealthSampleLedger.Entry] = [:]
        for (row, key, entry) in try file.rows("SELECT seq, content_key, hub_uuid, live_uuids, measured_at FROM health_ledger", read: { row in
            (row.int(0), row.text(1), HealthSampleLedger.Entry(
                hubUUID: row.text(2), liveUUIDs: Set(row.text(3).split(separator: " ").map(String.init)),
                measuredAt: row.date(4)))
        }) {
            entries[key] = entry
            rowByKey[key] = row
            nextRow = max(nextRow, row + 1)
        }
        saved = HealthSampleLedger(entries: entries)
        ledger = saved
    }

    /// Hands the news of one HealthKit page to `admit`, then saves what the ledger learned from
    /// it. The caller moves its HealthKit anchor only when this returns: after a throw the page
    /// must come again. If only the save failed Hub gets the batch twice, which readers dedupe by
    /// uuid; moving on instead would lose a later deletion of these samples for good.
    func record(items: [RawHealthSample], deleted: [String], prunedBefore cutoff: Date,
                admit: (_ items: [RawHealthSample], _ deleted: [String]) async throws -> Void) async throws -> Int {
        var next = ledger
        next.prune(before: cutoff)
        let news = next.news(items: items, deleted: deleted)
        if !news.items.isEmpty || !news.deleted.isEmpty { try await admit(news.items, news.deleted) }
        if !items.isEmpty || !deleted.isEmpty { try save(next) }
        ledger = next
        return news.items.count + news.deleted.count
    }

    private func save(_ next: HealthSampleLedger) throws {
        var rows = rowByKey
        var row = nextRow
        try file.transaction {
            for key in saved.entries.keys where next.entries[key] == nil {
                guard let gone = rows.removeValue(forKey: key) else { continue }
                try file.run("DELETE FROM health_ledger WHERE seq=?", [.int(gone)])
            }
            for (key, entry) in next.entries where saved.entries[key] != entry {
                if let known = rows[key] {
                    try file.run("UPDATE health_ledger SET hub_uuid=?, live_uuids=?, measured_at=? WHERE seq=?",
                                 [.text(entry.hubUUID), .text(Self.joined(entry)), .date(entry.measuredAt), .int(known)])
                } else {
                    try Self.insert(key, entry, row: row, into: file)
                    rows[key] = row
                    row += 1
                }
            }
        }
        saved = next
        rowByKey = rows
        nextRow = row
    }

    private static func joined(_ entry: HealthSampleLedger.Entry) -> String {
        entry.liveUUIDs.sorted().joined(separator: " ")
    }

    private static func insert(_ key: String, _ entry: HealthSampleLedger.Entry, row: Int64, into file: SQLiteFile) throws {
        try file.run("INSERT INTO health_ledger(seq,content_key,hub_uuid,live_uuids,measured_at) VALUES(?,?,?,?,?)",
                     [.int(row), .text(key), .text(entry.hubUUID), .text(joined(entry)), .date(entry.measuredAt)])
    }
}
