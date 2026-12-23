import CryptoKit
import Foundation
import SQLite3

/// Inactive producer foundation. Explicit lane budgets bound encoded pending
/// bytes and retained receipt slots, not total filesystem/capture staging use.
actor HubDurableOutbox {
    struct LaneBudget: Sendable {
        let maxBytes: Int64
        /// Conservative reservation for physical originals represented by a row.
        /// Metadata rows use zero; audio/glasses rows reserve their original length.
        let maxOriginalBytes: Int64
        let maxItems: Int64
        let maxTombstones: Int64

        init(maxBytes: Int64, maxItems: Int64, maxTombstones: Int64,
             maxOriginalBytes: Int64 = .max) throws {
            guard maxBytes > 0, maxOriginalBytes >= 0, maxItems > 0, maxTombstones > 0 else { throw Failure.invalidBudget }
            self.maxBytes = maxBytes; self.maxOriginalBytes = maxOriginalBytes
            self.maxItems = maxItems
            self.maxTombstones = maxTombstones
        }
    }

    struct Lease: Sendable {
        let externalID: String
        let encodedJSON: Data
        let expectedReceipt: HubExpectedStorageReceipt
        let expiresAt: Date
    }

    enum Failure: Error, Equatable {
        case invalidBudget, invalidEnvelope, invalidLease, laneFull, receiptSlotsFull
        case immutableConflict, notFound, receiptMismatch, corruptRecord
        case storage(Int32)
    }

    private let db: OpaquePointer
    private let budgets: [String: LaneBudget]
    private var gpsReceiptClaims: [UUID: UUID] = [:]
    private var preferFreshGPS = true
    /// `PRAGMA data_version` the lane totals were counted at; nil until they are first needed.
    private var totalsVersion: Int64?
    private var pendingIndexRequested = false

    init(url: URL, budgets: [String: LaneBudget]) throws {
        guard !budgets.isEmpty, budgets.keys.allSatisfy({ !$0.isEmpty }) else { throw Failure.invalidBudget }
        self.budgets = budgets
        var handle: OpaquePointer?
        let code = sqlite3_open_v2(url.path, &handle,
            SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        guard code == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw Failure.storage(code)
        }
        db = handle
        do {
            sqlite3_busy_timeout(db, 1_000)
            try execute("PRAGMA synchronous=FULL")
            try execute("PRAGMA temp_store=MEMORY")
            try execute("CREATE TABLE IF NOT EXISTS hub_outbox_v1 (id TEXT PRIMARY KEY, lane TEXT NOT NULL, body BLOB, body_hash TEXT NOT NULL, original_hash TEXT NOT NULL, original_bytes INTEGER NOT NULL, state INTEGER NOT NULL DEFAULT 0, lease_until REAL NOT NULL DEFAULT 0, receipt BLOB, processing_receipt BLOB)")
            try execute("CREATE TABLE IF NOT EXISTS hub_reservations_v1 (lane TEXT NOT NULL, reservation_key TEXT NOT NULL, bytes INTEGER NOT NULL, PRIMARY KEY(lane,reservation_key))")
            try migrateProcessingReceiptColumn()
            try ensureColumn("acked_at", type: "REAL")
            try execute("CREATE TABLE IF NOT EXISTS hub_gaps_v1 (lane TEXT NOT NULL, reason TEXT NOT NULL, first_at REAL NOT NULL, last_at REAL NOT NULL, count INTEGER NOT NULL, PRIMARY KEY(lane,reason))")
        } catch {
            sqlite3_close(handle)
            throw error
        }
    }

    deinit { sqlite3_close(db) }

    /// Same ID and bytes is a retry, including after ACK. Different immutable
    /// bytes conflict. Reserve a receipt slot now so ACK cannot exhaust it later.
    func enqueue(_ envelope: HubProducerEnvelope, externalOriginalBytes: Int64 = 0) throws {
        let lane = lane(for: envelope.route)
        guard let budget = budgets[lane] else { throw Failure.invalidBudget }
        guard envelope.source == "recall", !envelope.externalID.isEmpty,
              !envelope.encodedJSON.isEmpty,
              envelope.encodedJSON.count <= HubProducerContract.maximumEncodedJSONBytes,
              envelope.originalByteLength >= 0 else { throw Failure.invalidEnvelope }
        let hash = Self.digest(envelope.encodedJSON)
        // Not final when it fails: an event that is already stored needs no totals, and a new
        // one asks for them again below, where the failure is reported.
        try? refreshTotals()
        try transaction {
            if let existing = try row(envelope.externalID) {
                guard existing.lane == lane, existing.bodyHash == hash,
                      existing.originalHash == envelope.originalSHA256,
                      existing.originalBytes == envelope.originalByteLength else { throw Failure.immutableConflict }
                return
            }
            // Reserve one SQLite page per retained identity/receipt in addition
            // to actual JSON bytes. ACK cannot consume an unreserved receipt slot.
            let totals = try totals(lane)
            let reservations = try scalar("SELECT COALESCE(SUM(bytes),0) FROM hub_reservations_v1 WHERE lane=?", [.text(lane)])
            let bytes = Int64(envelope.encodedJSON.count) + 4096
            let originalBytes = Int64(envelope.originalByteLength)
            guard externalOriginalBytes >= 0, externalOriginalBytes <= budget.maxBytes,
                  bytes <= budget.maxBytes - externalOriginalBytes,
                  reservations <= budget.maxBytes - externalOriginalBytes - bytes,
                  totals.retainedCost <= budget.maxBytes - externalOriginalBytes - bytes - reservations,
                  originalBytes <= budget.maxOriginalBytes,
                  totals.pendingOriginalBytes <= budget.maxOriginalBytes - originalBytes,
                  totals.pendingCount < budget.maxItems else { throw Failure.laneFull }
            guard totals.count < budget.maxTombstones else { throw Failure.receiptSlotsFull }
            try execute("INSERT INTO hub_outbox_v1(id,lane,body,body_hash,original_hash,original_bytes) VALUES(?,?,?,?,?,?)",
                [.text(envelope.externalID), .text(lane), .blob(envelope.encodedJSON), .text(hash),
                 .text(envelope.originalSHA256 ?? ""), .int(Int64(envelope.originalByteLength))])
        }
    }

    /// What one retained row costs against its lane budget.
    ///
    /// A row that is not yet acknowledged keeps its body and one SQLite page (4096 B) reserved,
    /// so acknowledging it can never need an unreserved slot. After acknowledgement the body is
    /// gone and only the identity and receipt ledger remains; that is counted at its real byte
    /// size plus a fixed overhead, never above the page it was admitted with. Charging every
    /// acknowledged row a full page overstated each GPS row about nine times and filled the
    /// 32 MiB lane at ~8,192 rows (2026-10-11), rejecting every new position while nothing was
    /// actually near the disk limit. No receipt, identity or history is removed. This is
    /// byte accounting for the lane budget, not a guarantee about free disk space.
    private static let retainedCostSQL = retainedCostSQL("")

    /// `row` qualifies the columns: empty in a query, `NEW.` or `OLD.` in a trigger.
    private static func retainedCostSQL(_ row: String) -> String {
        """
        CASE WHEN \(row)state=2 AND \(row)body IS NULL THEN MIN(4096,
            COALESCE(length(CAST(\(row)id AS BLOB)),0) + COALESCE(length(CAST(\(row)lane AS BLOB)),0)
            + COALESCE(length(CAST(\(row)body_hash AS BLOB)),0) + COALESCE(length(CAST(\(row)original_hash AS BLOB)),0)
            + COALESCE(length(CAST(\(row)receipt AS BLOB)),0) + COALESCE(length(CAST(\(row)processing_receipt AS BLOB)),0)
            + 128)
        ELSE COALESCE(length(\(row)body),0) + 4096 END
        """
    }

    // MARK: - Lane totals

    /// What admission and the usage report need to know about one lane.
    ///
    /// Summing the table for each figure read it from end to end every time. With 257,000
    /// retained receipts (403 MB, 2026-12-23) that was four passes for every admission and 28
    /// for every usage report, twice a minute. The totals are counted once per process, then
    /// kept current by triggers on this connection inside the same transaction as the row they
    /// describe, so a rollback takes both back. They live in this connection's temporary
    /// schema: nothing is added to the file, and an older build reads it unchanged.
    private struct LaneTotals {
        var pendingCount: Int64 = 0
        var pendingCost: Int64 = 0
        var pendingBodyBytes: Int64 = 0
        var pendingOriginalBytes: Int64 = 0
        var acknowledgedCount: Int64 = 0
        var acknowledgedCost: Int64 = 0
        /// When the Hub last answered. It stays when that receipt is reclaimed.
        var lastAcknowledgedAt: Double?

        var count: Int64 { pendingCount + acknowledgedCount }
        var retainedCost: Int64 { pendingCost + acknowledgedCost }
    }

    private static let totalsColumns = """
        lane, pending_count, pending_cost, pending_body, pending_original, acked_count, acked_cost, last_acked_at
        """

    /// One row's share of its lane, in `totalsColumns` order.
    private static func totalsShareSQL(_ row: String, sign: String) -> String {
        """
        \(row)lane, \(sign)(\(row)state!=2),
        \(sign)(CASE WHEN \(row)state!=2 THEN \(retainedCostSQL(row)) ELSE 0 END),
        \(sign)COALESCE(length(\(row)body),0),
        \(sign)(CASE WHEN \(row)state!=2 THEN \(row)original_bytes ELSE 0 END),
        \(sign)(\(row)state=2),
        \(sign)(CASE WHEN \(row)state=2 THEN \(retainedCostSQL(row)) ELSE 0 END),
        CASE WHEN \(row)state=2 THEN \(row)acked_at END
        """
    }

    private static let addToTotalsSQL = """
        ON CONFLICT(lane) DO UPDATE SET
            pending_count=pending_count+excluded.pending_count, pending_cost=pending_cost+excluded.pending_cost,
            pending_body=pending_body+excluded.pending_body,
            pending_original=pending_original+excluded.pending_original,
            acked_count=acked_count+excluded.acked_count, acked_cost=acked_cost+excluded.acked_cost,
            last_acked_at=MAX(COALESCE(last_acked_at,excluded.last_acked_at),
                              COALESCE(excluded.last_acked_at,last_acked_at))
        """

    /// Counts the table when this connection has no totals yet, or when another connection has
    /// written since. Call it before `transaction` as well: a refused admission rolls back, and
    /// must not take a fresh count with it.
    private func refreshTotals() throws {
        let version = try scalar("PRAGMA data_version", [])
        guard version != totalsVersion else { return }
        try execute("""
            CREATE TEMP TABLE IF NOT EXISTS hub_lane_totals (lane TEXT PRIMARY KEY,
                pending_count INTEGER NOT NULL, pending_cost INTEGER NOT NULL, pending_body INTEGER NOT NULL,
                pending_original INTEGER NOT NULL, acked_count INTEGER NOT NULL, acked_cost INTEGER NOT NULL,
                last_acked_at REAL) WITHOUT ROWID
            """)
        let add = "INSERT INTO hub_lane_totals(\(Self.totalsColumns)) VALUES(\(Self.totalsShareSQL("NEW.", sign: "+"))) \(Self.addToTotalsSQL);"
        let take = "INSERT INTO hub_lane_totals(\(Self.totalsColumns)) VALUES(\(Self.totalsShareSQL("OLD.", sign: "-"))) \(Self.addToTotalsSQL);"
        try execute("CREATE TEMP TRIGGER IF NOT EXISTS hub_totals_insert AFTER INSERT ON main.hub_outbox_v1 BEGIN \(add) END")
        try execute("CREATE TEMP TRIGGER IF NOT EXISTS hub_totals_update AFTER UPDATE ON main.hub_outbox_v1 BEGIN \(take) \(add) END")
        try execute("CREATE TEMP TRIGGER IF NOT EXISTS hub_totals_delete AFTER DELETE ON main.hub_outbox_v1 BEGIN \(take) END")
        try execute("DELETE FROM temp.hub_lane_totals")
        // Row by row into the totals: GROUP BY would first copy every body and receipt to a sorter.
        try execute("""
            INSERT INTO temp.hub_lane_totals(\(Self.totalsColumns))
            SELECT \(Self.totalsShareSQL("", sign: "+")) FROM main.hub_outbox_v1 WHERE true \(Self.addToTotalsSQL)
            """)
        totalsVersion = version
    }

    private func totals(_ lane: String) throws -> LaneTotals {
        try refreshTotals()
        let statement = try prepare("SELECT \(Self.totalsColumns) FROM temp.hub_lane_totals WHERE lane=?", [.text(lane)])
        defer { sqlite3_finalize(statement) }
        guard try step(statement) == SQLITE_ROW else { return LaneTotals() }
        return LaneTotals(
            pendingCount: sqlite3_column_int64(statement, 1), pendingCost: sqlite3_column_int64(statement, 2),
            pendingBodyBytes: sqlite3_column_int64(statement, 3),
            pendingOriginalBytes: sqlite3_column_int64(statement, 4),
            acknowledgedCount: sqlite3_column_int64(statement, 5),
            acknowledgedCost: sqlite3_column_int64(statement, 6),
            lastAcknowledgedAt: sqlite3_column_type(statement, 7) == SQLITE_NULL
                ? nil : sqlite3_column_double(statement, 7))
    }

    /// Covers only rows still owed to the Hub, so finding the next one does not walk past every
    /// receipt. Built on first use, not in `init`: the first build reads the whole table and
    /// `init` runs on the main actor. Leasing works without it, so a build refused by a full
    /// disk must not stop the delivery that frees space.
    private func requestPendingIndex() {
        guard !pendingIndexRequested else { return }
        pendingIndexRequested = true
        try? execute("CREATE INDEX IF NOT EXISTS hub_outbox_pending_v1 ON hub_outbox_v1(lane) WHERE state!=2")
    }

    /// `state!=2` repeats the condition of `hub_outbox_pending_v1`: SQLite uses a partial index
    /// only when the query states it.
    static func nextLeaseSQL(order: String) -> String {
        "SELECT id FROM hub_outbox_v1 WHERE lane=? AND state!=2 AND (state=0 OR (state=1 AND lease_until<=?)) ORDER BY \(order) LIMIT 1"
    }

    static func lane(for route: HubRecallRoute) -> String {
        switch route {
        case .gpsDelivery: return "metadata-gps"
        case .healthSnapshot: return "metadata-health"
        case .geofence, .wifi, .channelReport, .nowPlaying: return "metadata-status"
        case .audioOriginal: return "audio-original"
        case .glassesOriginal: return "glasses-original"
        case .gpsTrack, .healthSamples, .motionActivity, .batteryLevel: return "metadata-raw"
        }
    }

    private func lane(for route: HubRecallRoute) -> String {
        let grouped = Self.lane(for: route)
        return budgets[grouped] != nil ? grouped : route.rawValue
    }

    /// Leasing never removes bytes. Expiry permits another attempt of the exact
    /// same body; separate instances serialize selection/update in one transaction.
    func leaseNext(lane: String, now: Date = Date(), duration: TimeInterval) throws -> Lease? {
        guard budgets[lane] != nil else { throw Failure.invalidBudget }
        let start = now.timeIntervalSince1970
        let end = start + duration
        guard start.isFinite, duration.isFinite, duration > 0, end.isFinite else { throw Failure.invalidLease }
        requestPendingIndex()
        return try transaction {
            let isGPS = lane == self.lane(for: .gpsDelivery)
            // Alternate live source-time priority with historical FIFO. Recovery
            // must not put the current fix behind hours of retained history.
            let order = isGPS && preferFreshGPS
                ? "julianday(CASE WHEN json_valid(CAST(body AS TEXT)) THEN json_extract(CAST(body AS TEXT),'$.occurred_at') END) DESC, rowid"
                : "rowid"
            let statement = try prepare(Self.nextLeaseSQL(order: order), [.text(lane), .double(start)])
            defer { sqlite3_finalize(statement) }
            guard try step(statement) == SQLITE_ROW else { return nil }
            let id = try textColumn(statement, 0)
            guard let record = try row(id), let body = record.body else { throw Failure.corruptRecord }
            try execute("UPDATE hub_outbox_v1 SET state=1, lease_until=? WHERE id=?", [.double(end), .text(id)])
            if isGPS { preferFreshGPS.toggle() }
            return Lease(externalID: id, encodedJSON: body, expectedReceipt: record.expected(id),
                         expiresAt: Date(timeIntervalSince1970: end))
        }
    }

    /// The only ACK entry point. Expectations and prior binding come from disk,
    /// not from the caller or server. Body release and receipt persistence commit
    /// atomically, so a crash leaves either a retryable body or a durable receipt.
    func acknowledge(responseData: Data, externalID: String) throws {
        try transaction {
            guard let record = try row(externalID) else { throw Failure.notFound }
            let prior = try record.receipt.map { try HubStorageReceipt.decode($0) }
            let receipt = try HubProducerContract.validateResponse(responseData: responseData,
                expected: record.expected(externalID), boundEventID: prior?.eventID)
            let processing: HubProcessingReceipt?
            if record.lane == "audio-original" {
                guard let processingObject = (try? JSONSerialization.jsonObject(with: responseData)) as? [String: Any],
                      let processingValue = processingObject["processing_receipt"],
                      let processingData = try? JSONSerialization.data(withJSONObject: processingValue) else {
                    throw HubProducerError.invalidProcessingReceipt
                }
                processing = try HubProcessingReceipt.decode(processingData, expectedOriginalEventID: receipt.eventID)
            } else {
                processing = nil
            }
            if let prior {
                let priorProcessing = record.processingReceipt.flatMap {
                    try? HubProcessingReceipt.decode($0, expectedOriginalEventID: receipt.eventID)
                }
                let processingBindingMatches: Bool
                if let priorProcessing, let processing {
                    processingBindingMatches = priorProcessing.jobID == processing.jobID
                        && priorProcessing.originalEventID == processing.originalEventID
                        && priorProcessing.pipelineVersion == processing.pipelineVersion
                } else {
                    processingBindingMatches = priorProcessing == nil && processing == nil
                }
                guard receipt == prior, processingBindingMatches else { throw Failure.receiptMismatch }
                if let processing, let priorProcessing,
                   processing.state != priorProcessing.state {
                    try execute("UPDATE hub_outbox_v1 SET processing_receipt=? WHERE id=?",
                                [.blob(try JSONEncoder().encode(processing)), .text(externalID)])
                }
                return
            }
            let encoded = try JSONSerialization.data(withJSONObject: [
                "receipt_version": receipt.receiptVersion, "source": receipt.source,
                "external_id": receipt.externalID, "event_id": receipt.eventID,
                "sha256": receipt.sha256.map { $0 as Any } ?? NSNull(),
                "byte_length": receipt.byteLength, "ingest_sequence": receipt.ingestSequence
            ])
            let processingEncoded = try processing.map { try JSONEncoder().encode($0) }
            guard encoded.count + (processingEncoded?.count ?? 0) <= 3072 else { throw Failure.receiptMismatch }
            if let processingEncoded {
                try execute("UPDATE hub_outbox_v1 SET state=2, body=NULL, receipt=?, processing_receipt=?, lease_until=0, acked_at=? WHERE id=?",
                            [.blob(encoded), .blob(processingEncoded), .double(Date().timeIntervalSince1970), .text(externalID)])
            } else {
                try execute("UPDATE hub_outbox_v1 SET state=2, body=NULL, receipt=?, lease_until=0, acked_at=? WHERE id=?",
                            [.blob(encoded), .double(Date().timeIntervalSince1970), .text(externalID)])
            }
        }
    }

    /// Body-free usage of one lane, split the way the budget is spent: rows still owed to the
    /// Hub (body + one reserved page each), the acknowledged identity/receipt ledger (counted by
    /// real size), and bytes reserved by producers outside the table.
    struct LaneUsage: Sendable, Equatable {
        let lane: String
        let pendingCount: Int64
        let pendingBytes: Int64
        let acknowledgedCount: Int64
        let acknowledgedBytes: Int64
        let reservedBytes: Int64
        let capBytes: Int64
        /// Newest acknowledgement written by this build; nil on rows acknowledged before the
        /// column existed.
        let lastReceiptAt: Date?
        let lastRejectionReason: String?
        let lastRejectionAt: Date?
        let rejectionCount: Int64

        var usedBytes: Int64 { pendingBytes + acknowledgedBytes + reservedBytes }
        var ratio: Double { capBytes > 0 ? Double(usedBytes) / Double(capBytes) : 1 }
    }

    func usage() throws -> [LaneUsage] {
        try budgets.keys.sorted().map { lane in
            let totals = try totals(lane)
            let rejection = try rejectionSummary(lane: lane)
            return LaneUsage(lane: lane, pendingCount: totals.pendingCount, pendingBytes: totals.pendingCost,
                             acknowledgedCount: totals.acknowledgedCount, acknowledgedBytes: totals.acknowledgedCost,
                             reservedBytes: try externalReservedBytes(lane: lane),
                             capBytes: budgets[lane]?.maxBytes ?? 0,
                             lastReceiptAt: totals.lastAcknowledgedAt.map { Date(timeIntervalSince1970: $0) },
                             lastRejectionReason: rejection.reason, lastRejectionAt: rejection.at,
                             rejectionCount: rejection.count)
        }
    }

    /// The most recent specific admission refusal (`admission_*`, not the generic
    /// `admission_failed`) and how many there have been.
    private func rejectionSummary(lane: String) throws -> (reason: String?, at: Date?, count: Int64) {
        let count = try scalar("SELECT COALESCE(SUM(count),0) FROM hub_gaps_v1 WHERE lane=? AND reason LIKE 'admission\\_%' ESCAPE '\\' AND reason!='admission_failed'", [.text(lane)])
        guard count > 0 else { return (nil, nil, 0) }
        let statement = try prepare("SELECT reason,last_at FROM hub_gaps_v1 WHERE lane=? AND reason LIKE 'admission\\_%' ESCAPE '\\' AND reason!='admission_failed' ORDER BY last_at DESC LIMIT 1", [.text(lane)])
        defer { sqlite3_finalize(statement) }
        guard try step(statement) == SQLITE_ROW else { return (nil, nil, count) }
        return (try textColumn(statement, 0), Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)), count)
    }

    func pendingBytes(lane: String) throws -> Int64 { try totals(lane).pendingBodyBytes }

    /// Atomically reserve/release bytes owned by a producer outside this actor.
    /// A zero reservation removes the key. Existing outbox rows remain untouched.
    func setExternalReservation(lane: String, key: String, bytes: Int64, externalOriginalBytes: Int64 = 0) throws {
        guard let budget = budgets[lane], !key.isEmpty, key.utf8.count <= 256, bytes >= 0 else {
            throw Failure.invalidEnvelope
        }
        if bytes > 0 { try refreshTotals() }
        try transaction {
            if bytes == 0 {
                try execute("DELETE FROM hub_reservations_v1 WHERE lane=? AND reservation_key=?", [.text(lane), .text(key)])
                return
            }
            let retained = try retainedBytes(lane: lane)
            let other = try scalar("SELECT COALESCE(SUM(bytes),0) FROM hub_reservations_v1 WHERE lane=? AND reservation_key<>?", [.text(lane), .text(key)])
            guard externalOriginalBytes >= 0, externalOriginalBytes <= budget.maxBytes,
                  bytes <= budget.maxBytes - externalOriginalBytes,
                  other <= budget.maxBytes - externalOriginalBytes - bytes,
                  retained <= budget.maxBytes - externalOriginalBytes - other - bytes else { throw Failure.laneFull }
            try execute("INSERT INTO hub_reservations_v1(lane,reservation_key,bytes) VALUES(?,?,?) ON CONFLICT(lane,reservation_key) DO UPDATE SET bytes=excluded.bytes", [.text(lane), .text(key), .int(bytes)])
        }
    }

    /// Process-owned capture reservations have no live writer after restart.
    /// Releasing these never removes source files, outbox bodies, or receipts.
    func recoverAudioCaptureReservations() throws {
        try transaction {
            try execute("DELETE FROM hub_reservations_v1 WHERE lane='audio-original' AND reservation_key LIKE 'audio-capture:%'")
        }
    }

    func externalReservedBytes(lane: String) throws -> Int64 {
        try scalar("SELECT COALESCE(SUM(bytes),0) FROM hub_reservations_v1 WHERE lane=?", [.text(lane)])
    }

    func retainedBytes(lane: String) throws -> Int64 { try totals(lane).retainedCost }

    struct GPSReceiptCandidate: Sendable {
        let externalID: String
        let chargedBytes: Int64
    }

    func claimGPSReceipt(observationID: UUID) -> UUID {
        let token = UUID()
        gpsReceiptClaims[token] = observationID
        return token
    }

    func releaseGPSReceiptClaim(_ token: UUID) {
        gpsReceiptClaims.removeValue(forKey: token)
    }

    /// Snapshot before reading producer ownership: an ACK created after this
    /// snapshot must not be collected using an older source-queue snapshot.
    func gpsReceiptReclamationCandidates() throws -> [GPSReceiptCandidate] {
        let lane = lane(for: .gpsDelivery)
        guard let budget = budgets[lane] else { throw Failure.invalidBudget }
        let used = try retainedBytes(lane: lane) + externalReservedBytes(lane: lane)
        guard used >= budget.maxBytes * 7 / 10 else { return [] }
        let statement = try prepare("SELECT id, \(Self.retainedCostSQL) FROM hub_outbox_v1 WHERE lane=? AND state=2 AND body IS NULL AND receipt IS NOT NULL ORDER BY rowid", [.text(lane)])
        defer { sqlite3_finalize(statement) }
        var result: [GPSReceiptCandidate] = []
        while try step(statement) == SQLITE_ROW {
            result.append(.init(externalID: try textColumn(statement, 0),
                                chargedBytes: sqlite3_column_int64(statement, 1)))
        }
        return result
    }

    /// Only Hub-ACKed GPS receipts with no remaining source or legacy-batch
    /// owner are recyclable. Pending bodies and other streams are never touched.
    func reclaimGPSReceipts(_ candidates: [GPSReceiptCandidate],
                            protecting observationIDs: Set<UUID>) throws -> Int {
        let lane = lane(for: .gpsDelivery)
        guard let budget = budgets[lane] else { throw Failure.invalidBudget }
        try refreshTotals()
        return try transaction {
            var used = try retainedBytes(lane: lane) + externalReservedBytes(lane: lane)
            let target = budget.maxBytes / 2
            let protectedIDs = observationIDs.union(gpsReceiptClaims.values)
            var removed = 0
            for candidate in candidates where used > target {
                guard let observationID = Self.gpsObservationID(candidate.externalID),
                      !protectedIDs.contains(observationID) else { continue }
                try execute("DELETE FROM hub_outbox_v1 WHERE id=? AND lane=? AND state=2 AND body IS NULL AND receipt IS NOT NULL",
                            [.text(candidate.externalID), .text(lane)])
                if sqlite3_changes(db) == 1 {
                    used -= candidate.chargedBytes
                    removed += 1
                }
            }
            return removed
        }
    }

    private static func gpsObservationID(_ externalID: String) -> UUID? {
        let parts = externalID.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "v1", parts[1] == HubRecallRoute.gpsDelivery.rawValue else { return nil }
        var encoded = String(parts[3]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
        guard let bytes = Data(base64Encoded: encoded), let value = String(data: bytes, encoding: .utf8) else { return nil }
        return UUID(uuidString: value)
    }

    func contains(externalID: String) throws -> Bool { try row(externalID) != nil }

    func matchesOriginal(externalID: String, sha256: String?, byteLength: Int) throws -> Bool {
        guard let record = try row(externalID) else { return false }
        return record.originalHash == sha256 && record.originalBytes == byteLength
    }

    /// Bounded body-free gap aggregation uses the independent control reserve.
    /// At most 128 fixed route/reason pairs; full/corrupt/disk failures propagate.
    func recordGap(lane: String, reason: String, at: Date = Date()) throws {
        guard lane.utf8.count <= 64, reason.utf8.count <= 64 else { throw Failure.invalidEnvelope }
        try transaction {
            let present = try scalar("SELECT COUNT(*) FROM hub_gaps_v1 WHERE lane=? AND reason=?", [.text(lane), .text(reason)])
            if present == 0 {
                guard try scalar("SELECT COUNT(*) FROM hub_gaps_v1", []) < 128 else { throw Failure.receiptSlotsFull }
            }
            try execute("INSERT INTO hub_gaps_v1 VALUES(?,?,?,?,1) ON CONFLICT(lane,reason) DO UPDATE SET last_at=excluded.last_at,count=count+1",
                        [.text(lane), .text(reason), .double(at.timeIntervalSince1970), .double(at.timeIntervalSince1970)])
        }
    }

    /// The hash of the envelope this identity was admitted with, for an acknowledged row.
    func storedBodyHash(externalID: String) throws -> String? {
        guard let record = try row(externalID), record.receipt != nil else { return nil }
        return record.bodyHash
    }

    func storedReceipt(externalID: String) throws -> HubStorageReceipt? {
        guard let record = try row(externalID), let receiptData = record.receipt else { return nil }
        if record.lane == "audio-original" {
            guard let processingData = record.processingReceipt,
                  let storage = try? HubStorageReceipt.decode(receiptData),
                  (try? HubProcessingReceipt.decode(processingData, expectedOriginalEventID: storage.eventID)) != nil else { return nil }
        }
        return try HubStorageReceipt.decode(receiptData)
    }

    private struct Record {
        let lane: String
        let body: Data?
        let bodyHash: String
        let originalHash: String?
        let originalBytes: Int
        let receipt: Data?
        let processingReceipt: Data?
        func expected(_ id: String) -> HubExpectedStorageReceipt {
            HubExpectedStorageReceipt(source: "recall", externalID: id, sha256: originalHash, byteLength: originalBytes)
        }
    }

    private func row(_ id: String) throws -> Record? {
        let statement = try prepare("SELECT lane,body,body_hash,original_hash,original_bytes,receipt,state,processing_receipt FROM hub_outbox_v1 WHERE id=?", [.text(id)])
        defer { sqlite3_finalize(statement) }
        guard try step(statement) == SQLITE_ROW else { return nil }
        let hash = try textColumn(statement, 3)
        let bytes = sqlite3_column_int64(statement, 4)
        guard bytes >= 0, let byteCount = Int(exactly: bytes) else { throw Failure.corruptRecord }
        let body = blobColumn(statement, 1)
        let receipt = blobColumn(statement, 5)
        let state = sqlite3_column_int(statement, 6)
        let processingReceipt = blobColumn(statement, 7)
        guard (state == 2 && body == nil && receipt != nil) ||
              ((state == 0 || state == 1) && body != nil && receipt == nil) else { throw Failure.corruptRecord }
        return Record(lane: try textColumn(statement, 0), body: body,
                      bodyHash: try textColumn(statement, 2), originalHash: hash.isEmpty ? nil : hash,
                      originalBytes: byteCount, receipt: receipt, processingReceipt: processingReceipt)
    }

    /// Additive, nullable column; existing rows keep NULL and nothing is rewritten.
    private func ensureColumn(_ name: String, type: String) throws {
        let statement = try prepare("PRAGMA table_info(hub_outbox_v1)")
        defer { sqlite3_finalize(statement) }
        var found = false
        while try step(statement) == SQLITE_ROW {
            if let column = sqlite3_column_text(statement, 1), String(cString: column) == name { found = true }
        }
        if !found { try execute("ALTER TABLE hub_outbox_v1 ADD COLUMN \(name) \(type)") }
    }

    private func migrateProcessingReceiptColumn() throws {
        let statement = try prepare("PRAGMA table_info(hub_outbox_v1)")
        defer { sqlite3_finalize(statement) }
        var found = false
        while try step(statement) == SQLITE_ROW {
            if let name = sqlite3_column_text(statement, 1), String(cString: name) == "processing_receipt" { found = true }
        }
        if !found { try execute("ALTER TABLE hub_outbox_v1 ADD COLUMN processing_receipt BLOB") }
    }

    private func transaction<T>(_ operation: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        let countedAt = totalsVersion
        do {
            let result = try operation()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            // Totals counted inside this transaction were rolled back with it.
            totalsVersion = countedAt
            throw error
        }
    }

    private enum Binding { case text(String), blob(Data), int(Int64), double(Double) }
    private func prepare(_ sql: String, _ values: [Binding] = []) throws -> OpaquePointer {
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else { throw Failure.storage(code) }
        do {
            for (index, value) in values.enumerated() {
                let position = Int32(index + 1)
                let code: Int32
                switch value {
                case .text(let string): code = sqlite3_bind_text(statement, position, string, -1, hubSQLiteTransient)
                case .blob(let data): code = data.withUnsafeBytes { sqlite3_bind_blob(statement, position, $0.baseAddress, Int32(data.count), hubSQLiteTransient) }
                case .int(let number): code = sqlite3_bind_int64(statement, position, number)
                case .double(let number): code = sqlite3_bind_double(statement, position, number)
                }
                guard code == SQLITE_OK else { throw Failure.storage(code) }
            }
            return statement
        } catch { sqlite3_finalize(statement); throw error }
    }

    private func step(_ statement: OpaquePointer) throws -> Int32 {
        let code = sqlite3_step(statement)
        guard code == SQLITE_ROW || code == SQLITE_DONE else { throw Failure.storage(code) }
        return code
    }

    private func execute(_ sql: String, _ values: [Binding] = []) throws {
        let statement = try prepare(sql, values)
        defer { sqlite3_finalize(statement) }
        // PRAGMAs may yield a row; ordinary mutations complete with SQLITE_DONE.
        while try step(statement) == SQLITE_ROW {}
    }

    private func scalar(_ sql: String, _ values: [Binding]) throws -> Int64 {
        let statement = try prepare(sql, values)
        defer { sqlite3_finalize(statement) }
        guard try step(statement) == SQLITE_ROW else { throw Failure.corruptRecord }
        return sqlite3_column_int64(statement, 0)
    }

    private func textColumn(_ statement: OpaquePointer, _ column: Int32) throws -> String {
        guard let value = sqlite3_column_text(statement, column) else { throw Failure.corruptRecord }
        return String(cString: value)
    }

    private func blobColumn(_ statement: OpaquePointer, _ column: Int32) -> Data? {
        guard let value = sqlite3_column_blob(statement, column) else { return nil }
        return Data(bytes: value, count: Int(sqlite3_column_bytes(statement, column)))
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private let hubSQLiteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
