import Foundation
import SQLite3

// SQLite through the system library (libsqlite3 ships with macOS and iOS).
// Platform-neutral: keep this file identical in both hosts.
//
// An app reaches only the file the person chose in the connection form:
// ATTACH, DETACH and VACUUM INTO are refused, as are the SQL functions and
// pragmas that could step outside the database (fts3_tokenizer, writable_schema).
// Read-only connections open the file read-only.

struct SQLiteError: LocalizedError {
  let code: Int32
  let message: String
  var errorDescription: String? { message }
}

/// One SQLite connection. Use it from one queue; interrupt() and close() may
/// come from another thread.
final class SQLiteClient {
  struct Column { var name: String, table: String, type: String }

  struct Result {
    var columns: [Column] = []
    var rows: [[Any]] = []
    var truncated = false
    var affected = 0
    var insertID: Int64?
  }

  let path: String
  private var db: OpaquePointer?
  private let lock = NSLock()

  var serverVersion: String { String(cString: sqlite3_libversion()) }

  /// Opens an existing file; a missing one is an error (the form creates new ones).
  init(path: String, readOnly: Bool) throws {
    self.path = Self.expand(path)
    guard FileManager.default.fileExists(atPath: self.path) else {
      throw SQLiteError(code: SQLITE_CANTOPEN, message: "There's no SQLite database at \(self.path).")
    }
    let flags = (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE) | SQLITE_OPEN_FULLMUTEX
    var handle: OpaquePointer?
    let rc = sqlite3_open_v2(self.path, &handle, flags, nil)
    guard rc == SQLITE_OK, let handle else {
      let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "out of memory"
      sqlite3_close_v2(handle)
      throw SQLiteError(code: rc, message: "Can't open \(self.path): \(message)")
    }
    db = handle
    sqlite3_extended_result_codes(handle, 1)
    sqlite3_busy_timeout(handle, 5000)
    sqlite3_limit(handle, SQLITE_LIMIT_ATTACHED, 0)
    sqlite3_set_authorizer(handle, { _, action, first, second, _, _ in
      switch action {
      case SQLITE_ATTACH, SQLITE_DETACH: return SQLITE_DENY
      case SQLITE_PRAGMA:
        let name = first.map { String(cString: $0).lowercased() } ?? ""
        return name == "writable_schema" ? SQLITE_DENY : SQLITE_OK
      case SQLITE_FUNCTION:
        let name = second.map { String(cString: $0).lowercased() } ?? ""
        return name == "fts3_tokenizer" || name == "load_extension" ? SQLITE_DENY : SQLITE_OK
      default: return SQLITE_OK
      }
    }, nil)
    // REGEXP, which SQLite parses but doesn't define.
    sqlite3_create_function_v2(handle, "regexp", 2, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { context, count, values in
      guard count == 2, let values, let pattern = sqlite3_value_text(values[0]), let text = sqlite3_value_text(values[1]) else {
        sqlite3_result_null(context); return
      }
      let p = String(cString: pattern), s = String(cString: text)
      guard let regex = try? NSRegularExpression(pattern: p) else {
        sqlite3_result_error(context, "Invalid regular expression.", -1); return
      }
      sqlite3_result_int(context, regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) == nil ? 0 : 1)
    }, nil, nil, nil)
  }

  deinit { close() }

  static func expand(_ path: String) -> String { (path as NSString).expandingTildeInPath }

  /// Stops the running statement; safe from any thread.
  func interrupt() {
    lock.withLock { if let db { sqlite3_interrupt(db) } }
  }

  func close() {
    let handle = lock.withLock { () -> OpaquePointer? in defer { db = nil }; return db }
    guard let handle else { return }
    sqlite3_interrupt(handle)
    sqlite3_close_v2(handle)   // waits for a running step (serialized mode), then closes
  }

  private func failure(_ db: OpaquePointer, _ rc: Int32) -> SQLiteError {
    if rc & 0xFF == SQLITE_INTERRUPT { return SQLiteError(code: rc, message: "The query was stopped.") }
    return SQLiteError(code: rc, message: String(cString: sqlite3_errmsg(db)))
  }

  /// Runs every statement in `sql`; `params` bind to the first one's `?`s.
  /// Returns the last result that has columns, otherwise the last one.
  func query(_ sql: String, params: [Any] = [], maxRows: Int = .max, maxCell: Int = .max, maxBytes: Int = 48 << 20) throws -> Result {
    guard let db = lock.withLock({ db }) else { throw MySQLError.closed }
    var results: [Result] = []
    var bound = false
    let text = Array(sql.utf8CString)
    try text.withUnsafeBufferPointer { buffer in
      var next: UnsafePointer<CChar>? = buffer.baseAddress
      while let start = next, start.pointee != 0 {
        var statement: OpaquePointer?
        var tail: UnsafePointer<CChar>?
        let rc = sqlite3_prepare_v2(db, start, -1, &statement, &tail)
        guard rc == SQLITE_OK else { throw failure(db, rc) }
        next = tail
        guard let statement else { continue }       // whitespace or a comment
        defer { sqlite3_finalize(statement) }
        if !bound {
          bound = true
          let expected = Int(sqlite3_bind_parameter_count(statement))
          guard expected == params.count else {
            throw SQLiteError(code: SQLITE_RANGE, message: "The statement has \(expected) ? placeholders but \(params.count) values.")
          }
          for (index, value) in params.enumerated() { try bind(statement, Int32(index + 1), value, db) }
        } else if sqlite3_bind_parameter_count(statement) > 0 {
          throw SQLiteError(code: SQLITE_RANGE, message: "Only the first statement can have ? placeholders.")
        }
        results.append(try run(statement, db, maxRows: maxRows, maxCell: maxCell, maxBytes: maxBytes))
      }
    }
    if !bound && !params.isEmpty { throw SQLiteError(code: SQLITE_RANGE, message: "There's no statement for the values.") }
    return results.last(where: { !$0.columns.isEmpty }) ?? results.last ?? Result()
  }

  private func bind(_ statement: OpaquePointer, _ index: Int32, _ value: Any, _ db: OpaquePointer) throws {
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    let rc: Int32
    switch value {
    case is NSNull: rc = sqlite3_bind_null(statement, index)
    case let n as NSNumber where CFGetTypeID(n) == CFBooleanGetTypeID(): rc = sqlite3_bind_int(statement, index, n.boolValue ? 1 : 0)
    case let n as NSNumber:
      rc = CFNumberIsFloatType(n) ? sqlite3_bind_double(statement, index, n.doubleValue) : sqlite3_bind_int64(statement, index, n.int64Value)
    case let s as String: rc = sqlite3_bind_text(statement, index, s, -1, transient)
    default: rc = sqlite3_bind_text(statement, index, String(describing: value), -1, transient)
    }
    guard rc == SQLITE_OK else { throw failure(db, rc) }
  }

  private func run(_ statement: OpaquePointer, _ db: OpaquePointer, maxRows: Int, maxCell: Int, maxBytes: Int) throws -> Result {
    var result = Result()
    let count = Int(sqlite3_column_count(statement))
    for i in 0..<Int32(count) {
      result.columns.append(Column(name: sqlite3_column_name(statement, i).map { String(cString: $0) } ?? "",
                                   table: sqlite3_column_table_name(statement, i).map { String(cString: $0) } ?? "",
                                   type: sqlite3_column_decltype(statement, i).map { String(cString: $0).uppercased() } ?? ""))
    }
    let changesBefore = Int64(sqlite3_total_changes(db))
    var bytes = 0
    while true {
      let rc = sqlite3_step(statement)
      if rc == SQLITE_DONE { break }
      guard rc == SQLITE_ROW else { throw failure(db, rc) }
      if result.rows.count >= maxRows || bytes > maxBytes { result.truncated = true; continue }
      var row = [Any]()
      row.reserveCapacity(count)
      for i in 0..<Int32(count) {
        let type = sqlite3_column_type(statement, i)
        if result.rows.isEmpty && result.columns[Int(i)].type.isEmpty {   // expressions: the first row's storage class
          result.columns[Int(i)].type = [SQLITE_INTEGER: "INTEGER", SQLITE_FLOAT: "REAL", SQLITE_TEXT: "TEXT", SQLITE_BLOB: "BLOB"][type] ?? ""
        }
        switch type {
        case SQLITE_NULL: row.append(NSNull()); bytes += 4
        case SQLITE_INTEGER: row.append(String(sqlite3_column_int64(statement, i))); bytes += 8
        case SQLITE_FLOAT:
          let d = sqlite3_column_double(statement, i)
          row.append(d.rounded() == d && abs(d) < 1e15 ? String(format: "%.1f", d) : String(d)); bytes += 8
        case SQLITE_BLOB:
          let n = Int(sqlite3_column_bytes(statement, i))
          let data = sqlite3_column_blob(statement, i).map { Data(bytes: $0, count: min(n, min(maxCell, 4096))) } ?? Data()
          row.append(["$b": data.base64EncodedString(), "n": n]); bytes += min(n, maxCell) + 4
        default:
          let n = Int(sqlite3_column_bytes(statement, i))
          let cell = sqlite3_column_text(statement, i).map { Array(UnsafeBufferPointer(start: $0, count: n))[...] } ?? []
          row.append(MySQLClient.value(cell, binary: false, maxCell: maxCell)); bytes += min(n, maxCell) + 4
        }
      }
      result.rows.append(row)
    }
    if count == 0 {
      let changed = Int64(sqlite3_total_changes(db)) - changesBefore
      result.affected = sqlite3_stmt_readonly(statement) != 0 ? 0 : Int(changed > 0 ? sqlite3_changes(db) : 0)
      let sql = sqlite3_sql(statement).map { String(cString: $0) } ?? ""
      if result.affected > 0, sql.range(of: #"^\s*(INSERT|REPLACE)\b"#, options: [.regularExpression, .caseInsensitive]) != nil {
        result.insertID = sqlite3_last_insert_rowid(db)
      }
    }
    return result
  }
}
