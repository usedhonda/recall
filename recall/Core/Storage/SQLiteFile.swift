import Foundation
import SQLite3

/// One SQLite file with a single owner, for state that changes a few rows at a time. A change
/// is durable when `transaction` returns and leaves no trace when it throws.
final class SQLiteFile {
    struct Failure: Error, LocalizedError {
        let code: Int32
        var errorDescription: String? { "Local database error \(code)." }
    }

    enum Value { case text(String), blob(Data), int(Int64), date(Date), null }

    /// The current result row; valid only inside the closure it is passed to.
    struct Row {
        fileprivate let statement: OpaquePointer

        func isNull(_ column: Int32) -> Bool { sqlite3_column_type(statement, column) == SQLITE_NULL }
        func int(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }
        func text(_ column: Int32) -> String { sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "" }
        func date(_ column: Int32) -> Date { Date(timeIntervalSinceReferenceDate: sqlite3_column_double(statement, column)) }
        func blob(_ column: Int32) -> Data {
            guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
        }
    }

    private let db: OpaquePointer
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// The file and its journal are readable from the first unlock after a restart, so
    /// background work can use them.
    init(url: URL) throws {
        var handle: OpaquePointer?
        let code = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE
            | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_FILEPROTECTION_COMPLETEUNTILFIRSTUSERAUTHENTICATION, nil)
        guard code == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw Failure(code: code)
        }
        db = handle
        sqlite3_busy_timeout(db, 1_000)
    }

    deinit { sqlite3_close(db) }

    func run(_ sql: String, _ values: [Value] = []) throws {
        _ = try rows(sql, values) { _ in }
    }

    func rows<T>(_ sql: String, _ values: [Value] = [], read: (Row) throws -> T) throws -> [T] {
        var prepared: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &prepared, nil))
        guard let statement = prepared else { return [] }
        defer { sqlite3_finalize(statement) }
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            switch value {
            case .text(let text): try check(sqlite3_bind_text(statement, position, text, -1, Self.transient))
            case .blob(let data):
                try check(data.withUnsafeBytes {
                    sqlite3_bind_blob(statement, position, $0.baseAddress, Int32(data.count), Self.transient)
                })
            case .int(let number): try check(sqlite3_bind_int64(statement, position, number))
            // `Date`'s own clock: the stored value is the same number, so it reads back equal.
            case .date(let date): try check(sqlite3_bind_double(statement, position, date.timeIntervalSinceReferenceDate))
            case .null: try check(sqlite3_bind_null(statement, position))
            }
        }
        var result: [T] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { return result }
            guard code == SQLITE_ROW else { throw Failure(code: code) }
            result.append(try read(Row(statement: statement)))
        }
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try run("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try run("COMMIT")
            return result
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    private func check(_ code: Int32) throws {
        guard code == SQLITE_OK else { throw Failure(code: code) }
    }
}
