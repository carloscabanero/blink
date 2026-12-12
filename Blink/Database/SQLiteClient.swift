import Foundation
import SQLite3

// SQLite through the system library (libsqlite3 ships with macOS and iOS),
// and SQLite files on an SSH host through that host's sqlite3 shell
// (RemoteSQLiteClient, below). Platform-neutral: keep this file identical in
// both hosts.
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

// MARK: - SQLite on an SSH host

/// The shell on the SSH host ended (refused the file, has no sqlite3, quit
/// after a safe-mode violation, or the connection dropped).
struct RemoteShellEnded: LocalizedError {
  let message: String
  var errorDescription: String? { message }
}

/// A SQLite file on an SSH host, through that host's own `sqlite3` shell run
/// in safe mode (SQLite 3.37 or newer): no .shell or .system, ATTACH (so no
/// VACUUM INTO), readfile/writefile or extensions, and the shell quits if one
/// is tried. On top of that, statements are split here and sent one at a
/// time, a statement that would reach the shell as a dot command is refused,
/// and so is PRAGMA writable_schema.
///
/// The shell prints results with `.mode quote`, as SQL literals, so integers,
/// reals, text and blobs keep their types; a random marker printed after each
/// statement ends its output. `?` parameters are written into the statement
/// as literals. Results can't name their source table (the shell doesn't say).
///
/// A running statement doesn't notice the SSH session closing, so stopping
/// one sends the shell SIGINT through a second command on the host (`runOnHost`);
/// in batch mode that stops the statement and ends the shell.
final class RemoteSQLiteClient {
  typealias Result = SQLiteClient.Result

  let path: String
  let host: String
  private(set) var serverVersion = ""
  private let stream: MySQLTransport
  private var buffer: [UInt8] = []
  private var head = 0
  private var totalChanges = 0
  private let lock = NSLock()
  private var closed = false
  private var running = false
  private var pid = 0
  private let runOnHost: ((String) -> Void)?

  /// The command that starts the shell, for the SSH server's login shell
  /// (wrapped in sh -c so bash, zsh, fish and csh all run it the same way).
  static func command(path: String, readOnly: Bool) -> String {
    func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    let file = path.hasPrefix("~/") ? "~/" + quote(String(path.dropFirst(2))) : quote(path)
    let script = "exec 2>&1; test -f \(file) || { echo 'wink-sqlite: missing'; exit 3; }; "
      + "command -v sqlite3 >/dev/null || { echo 'wink-sqlite: no sqlite3'; exit 4; }; "
      + "echo \"wink-sqlite: pid $$\"; exec sqlite3 -safe -batch\(readOnly ? " -readonly" : "") \(file)"
    return "sh -c " + quote(script)
  }

  /// SIGINT for the shell `pid`, if it's still sqlite3.
  static func interruptCommand(pid: Int) -> String {
    "sh -c 'case \"$(ps -o comm= -p \(pid) 2>/dev/null)\" in *sqlite3*) kill -INT \(pid);; esac'"
  }

  /// `transport` reads the shell's output (stdout and stderr) and writes its
  /// input; `runOnHost` runs a short command on the same host and waits for it.
  init(transport: MySQLTransport, path: String, host: String, runOnHost: ((String) -> Void)? = nil) throws {
    self.path = path
    self.host = host
    self.stream = transport
    self.runOnHost = runOnHost
    do {
      var seen: [String] = []
      while pid == 0 {
        guard let line = try readLine() else { throw ended(seen) }
        let text = String(decoding: line, as: UTF8.self)
        if text.hasPrefix("wink-sqlite: pid ") { pid = Int(text.dropFirst(17)) ?? -1 } else { seen.append(text) }
      }
      // Login files may print something first; only a closed shell is an error here.
      _ = try exchange(".mode quote\n.headers on\n.changes on\n", maxRows: 0, maxCell: 0, maxBytes: 0, quiet: true)
      let version = try exchange("SELECT sqlite_version();\n", maxRows: 1, maxCell: 64, maxBytes: 1 << 16)
      serverVersion = version.rows.first?.first as? String ?? ""
    } catch {
      transport.close()
      throw error
    }
  }

  deinit { close() }

  /// Stops the running statement by ending the shell (the session reconnects).
  func interrupt() { close() }

  func close() {
    let (first, busy) = lock.withLock { () -> (Bool, Bool) in defer { closed = true }; return (!closed, running) }
    guard first else { return }
    if busy, pid > 0, let runOnHost {
      let command = Self.interruptCommand(pid: pid)
      DispatchQueue.global().async { runOnHost(command) }
    }
    stream.close()
  }

  private var isClosed: Bool { lock.withLock { closed } }

  // MARK: Statements

  /// Runs every statement in `sql`; `params` are written into the first one's `?`s.
  /// Returns the last result that has columns, otherwise the last one.
  func query(_ sql: String, params: [Any] = [], maxRows: Int = .max, maxCell: Int = .max, maxBytes: Int = 48 << 20) throws -> Result {
    var pieces = try Self.statements(sql)
    guard !pieces.isEmpty else {
      if !params.isEmpty { throw SQLiteError(code: SQLITE_RANGE, message: "There's no statement for the values.") }
      return Result()
    }
    pieces[0] = try Self.inline(pieces[0], params)
    for piece in pieces.dropFirst() where try Self.placeholders(piece) > 0 {
      throw SQLiteError(code: SQLITE_RANGE, message: "Only the first statement can have ? placeholders.")
    }
    var results: [Result] = []
    for piece in pieces { results.append(try run(piece, maxRows: maxRows, maxCell: maxCell, maxBytes: maxBytes)) }
    return results.last(where: { !$0.columns.isEmpty }) ?? results.last ?? Result()
  }

  private static let writableSchema = try! NSRegularExpression(pattern: #"\bwritable_schema\b"#, options: .caseInsensitive)
  private static let insert = try! NSRegularExpression(pattern: #"^(INSERT|REPLACE)\b"#, options: .caseInsensitive)
  private static let query = try! NSRegularExpression(pattern: #"^\(*\s*(SELECT|WITH)\b"#, options: .caseInsensitive)

  private static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
    regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
  }

  private func run(_ statement: String, maxRows: Int, maxCell: Int, maxBytes: Int) throws -> Result {
    let code = String(Self.code(statement))
    if code.hasPrefix(".") { throw SQLiteError(code: SQLITE_AUTH, message: "Dot commands aren't allowed.") }
    if Self.matches(Self.writableSchema, statement) { throw SQLiteError(code: SQLITE_AUTH, message: "PRAGMA writable_schema isn't allowed.") }
    var result = try exchange(statement + "\n", maxRows: maxRows, maxCell: maxCell, maxBytes: maxBytes)
    if result.columns.isEmpty, Self.matches(Self.query, code), let body = statement.lastIndex(of: ";").map({ statement[..<$0] }) {
      // The shell prints no header for an empty result; a LEFT JOIN that
      // matches nothing yields one row of NULLs under the query's columns.
      if let empty = try? exchange("SELECT q.* FROM (SELECT 1) LEFT JOIN (\n\(body)\n) AS q ON 0;\n", maxRows: 0, maxCell: 0, maxBytes: 0) {
        var seen = Set<String>()
        result.columns = empty.columns.map { column in
          var c = column
          // The subquery renames repeated names to name:1, name:2.
          if let colon = c.name.lastIndex(of: ":"), c.name[c.name.index(after: colon)...].allSatisfy(\.isNumber),
             seen.contains(String(c.name[..<colon])) { c.name = String(c.name[..<colon]) }
          seen.insert(c.name)
          return c
        }
      }
    }
    if result.affected > 0, Self.matches(Self.insert, code),
       let id = try? exchange("SELECT last_insert_rowid();\n", maxRows: 1, maxCell: 64, maxBytes: 1 << 16).rows.first?.first as? String {
      result.insertID = Int64(id)
    }
    return result
  }

  /// `text` without leading whitespace and comments.
  static func code(_ text: String) -> Substring {
    var s = Substring(text)
    while true {
      s = s.drop(while: \.isWhitespace)
      if s.hasPrefix("--") { s = s.drop(while: { $0 != "\n" }); continue }
      if s.hasPrefix("/*") {
        guard let end = s.range(of: "*/") else { return s }
        s = s[end.upperBound...]; continue
      }
      return s
    }
  }

  /// Splits `sql` into complete statements, each ending with `;`.
  static func statements(_ sql: String) throws -> [String] {
    let bytes = Array(sql.utf8)
    var out: [String] = []
    var start = 0
    for i in bytes.indices where bytes[i] == UInt8(ascii: ";") {
      let piece = String(decoding: bytes[start...i], as: UTF8.self)
      if sqlite3_complete(piece) != 0 { out.append(piece); start = i + 1 }
    }
    let rest = String(decoding: bytes[start...], as: UTF8.self)
    if !code(rest).isEmpty {
      let closed = rest + "\n;"
      guard sqlite3_complete(closed) != 0 else {
        throw SQLiteError(code: SQLITE_ERROR, message: "The statement is incomplete (an unclosed quote, comment or trigger body).")
      }
      out.append(closed)
    }
    return out.filter { let c = code($0); return !c.isEmpty && c != ";" }
  }

  /// Walks `sql` outside strings, quoted names and comments; `visit` gets
  /// each `?` and the parameter number written after it (if any).
  private static func eachPlaceholder(_ sql: String, _ visit: (Range<String.Index>, Int?) throws -> Void) throws {
    var i = sql.startIndex
    func skip(to end: Character) {
      i = sql.index(after: i)
      while i < sql.endIndex && sql[i] != end { i = sql.index(after: i) }
      if i < sql.endIndex { i = sql.index(after: i) }
    }
    while i < sql.endIndex {
      let c = sql[i]
      switch c {
      case "'", "\"", "`": skip(to: c)
      case "[": skip(to: "]")
      case "-" where sql[i...].hasPrefix("--"):
        while i < sql.endIndex && sql[i] != "\n" { i = sql.index(after: i) }
      case "/" where sql[i...].hasPrefix("/*"):
        if let end = sql[i...].range(of: "*/") { i = end.upperBound } else { i = sql.endIndex }
      case "?":
        var end = sql.index(after: i)
        while end < sql.endIndex, sql[end].isASCII, sql[end].isNumber { end = sql.index(after: end) }
        let number = Int(sql[sql.index(after: i)..<end])
        try visit(i..<end, number)
        i = end
      default: i = sql.index(after: i)
      }
    }
  }

  static func placeholders(_ sql: String) throws -> Int {
    var n = 0
    try eachPlaceholder(sql) { _, _ in n += 1 }
    return n
  }

  /// Writes `params` into `sql`'s `?` (and `?NNN`) placeholders as SQL literals.
  static func inline(_ sql: String, _ params: [Any]) throws -> String {
    var found: [(Range<String.Index>, Int)] = []
    var next = 1
    try eachPlaceholder(sql) { range, number in
      let index = number ?? next
      next = max(next, index) + 1
      found.append((range, index))
    }
    let expected = found.map(\.1).max() ?? 0
    guard expected == params.count else {
      throw SQLiteError(code: SQLITE_RANGE, message: "The statement has \(expected) ? placeholders but \(params.count) values.")
    }
    var out = sql
    for (range, index) in found.reversed() { out.replaceSubrange(range, with: literal(params[index - 1])) }
    return out
  }

  static func literal(_ value: Any) -> String {
    switch value {
    case is NSNull: return "NULL"
    case let n as NSNumber where CFGetTypeID(n) == CFBooleanGetTypeID(): return n.boolValue ? "1" : "0"
    case let n as NSNumber:
      guard CFNumberIsFloatType(n) else { return String(n.int64Value) }
      let d = n.doubleValue
      if d.isNaN { return "NULL" }
      if d.isInfinite { return d > 0 ? "9e999" : "-9e999" }
      let s = String(format: "%.17g", d)
      return s.contains(where: { $0 == "." || $0 == "e" || $0 == "n" || $0 == "i" }) ? s : s + ".0"
    case let s as String: return text(s)
    default: return text(String(describing: value))
    }
  }

  private static func text(_ s: String) -> String {
    if s.contains("\0") { return "CAST(X'" + s.utf8.map { String(format: "%02X", $0) }.joined() + "' AS TEXT)" }
    return "'" + s.replacingOccurrences(of: "'", with: "''") + "'"
  }

  // MARK: Talking to the shell

  /// Sends `input` and a marker, and reads the output up to the marker.
  private func exchange(_ input: String, maxRows: Int, maxCell: Int, maxBytes: Int, quiet: Bool = false) throws -> Result {
    let marker = "wink-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    var messages: [String] = []
    do {
      try Array((input + ".print \(marker)\n").utf8).withUnsafeBytes { try stream.write($0) }
    } catch {
      throw ended(messages)
    }
    var result = Result()
    var header = true
    var pending: [UInt8] = []
    var quotes = 0
    var bytes = 0
    var error: String?
    lock.withLock { running = true }
    defer { lock.withLock { running = false } }
    while true {
      guard let line = try readLine() else { throw ended(messages) }
      if pending.isEmpty && line.elementsEqual(marker.utf8) { break }
      // A value can span lines (older shells print raw line breaks in text):
      // a record is complete when its quotes are balanced.
      if !pending.isEmpty { pending.append(10) }
      pending += line
      quotes += line.reduce(0) { $0 + ($1 == 0x27 ? 1 : 0) }
      guard quotes % 2 == 0 else { continue }
      let record = pending
      pending = []; quotes = 0
      switch quiet ? .message : Self.recordKind(record) {
      case .changes:
        if let total = Self.totalChanges(record) {
          if result.columns.isEmpty { result.affected = max(0, total - totalChanges) }
          totalChanges = total
        }
      case .message:
        let text = String(decoding: record, as: UTF8.self)
        messages.append(text)
        if error == nil && !quiet { error = Self.errorText(text) }
      case .values:
        if header {
          header = false
          result.columns = try Self.values(record).map { SQLiteClient.Column(name: Self.string($0), table: "", type: "") }
          continue
        }
        if result.rows.count >= maxRows || bytes > maxBytes { result.truncated = true; continue }
        let values = try Self.values(record)
        var row: [Any] = []
        row.reserveCapacity(values.count)
        for (i, value) in values.enumerated() {
          if result.rows.isEmpty, i < result.columns.count, result.columns[i].type.isEmpty { result.columns[i].type = value.storageClass }
          switch value {
          case .null: row.append(NSNull()); bytes += 4
          case .integer(let s): row.append(s); bytes += 8
          case .real(let d): row.append(d.rounded() == d && abs(d) < 1e15 ? String(format: "%.1f", d) : String(d)); bytes += 8
          case .text(let t): row.append(MySQLClient.value(t[...], binary: false, maxCell: maxCell)); bytes += min(t.count, maxCell) + 4
          case .blob(let b):
            row.append(["$b": Data(b.prefix(min(maxCell, 4096))).base64EncodedString(), "n": b.count]); bytes += min(b.count, maxCell) + 4
          }
        }
        result.rows.append(row)
      }
    }
    if let error {
      if result.columns.isEmpty { result.affected = 0 }
      throw SQLiteError(code: SQLITE_ERROR, message: error)
    }
    return result
  }

  private func readLine() throws -> [UInt8]? {
    while true {
      if let nl = buffer[head...].firstIndex(of: 10) {
        var end = nl
        if end > head && buffer[end - 1] == 13 { end -= 1 }
        let line = Array(buffer[head..<end])
        head = nl + 1
        if head > 1 << 20 { buffer.removeFirst(head); head = 0 }
        return line
      }
      var chunk = [UInt8](repeating: 0, count: 65536)
      let n: Int
      do { n = try chunk.withUnsafeMutableBytes { try stream.read($0) } }
      catch { if isClosed { throw MySQLError.closed }; return nil }
      if n == 0 {
        if isClosed { throw MySQLError.closed }
        guard head < buffer.count else { return nil }
        let rest = Array(buffer[head...]); buffer = []; head = 0
        return rest
      }
      buffer += chunk[..<n]
    }
  }

  /// The shell is gone: say why, from what it printed last.
  private func ended(_ seen: [String]) -> Error {
    if isClosed { return MySQLError.closed }
    var lines = seen
    while let line = try? readLine() { lines.append(String(decoding: line, as: UTF8.self)); if lines.count > 200 { lines.removeFirst() } }
    close()
    let text = lines.joined(separator: "\n")
    if text.contains("wink-sqlite: missing") { return RemoteShellEnded(message: "There's no SQLite database at \(path) on \(host).") }
    if text.contains("wink-sqlite: no sqlite3") {
      return RemoteShellEnded(message: "\(host) has no sqlite3 command. Install SQLite 3.37 or newer there (for example the sqlite3 package).")
    }
    if text.contains("unknown option") {
      return RemoteShellEnded(message: "The sqlite3 on \(host) is too old: SQLite over SSH needs 3.37 or newer, for its safe mode.")
    }
    if let refused = lines.last(where: { $0.contains("in safe mode") }) {
      return RemoteShellEnded(message: "The sqlite3 shell on \(host) refused that and closed: \(Self.errorText(refused))")
    }
    let tail = lines.suffix(3).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    return RemoteShellEnded(message: "The sqlite3 shell on \(host) closed" + (tail.isEmpty ? "." : ": \(tail)"))
  }

  // MARK: Reading the shell's output

  private enum RecordKind { case values, changes, message }

  private static func recordKind(_ r: [UInt8]) -> RecordKind {
    guard let first = r.first else { return .message }
    if r.starts(with: Array("changes: ".utf8)) { return .changes }
    if first == 0x27 || first == UInt8(ascii: "-") || first == UInt8(ascii: "+") || (0x30...0x39).contains(first) { return .values }
    for prefix in ["NULL", "Inf", "x'", "X'", "unistr(", "replace(", "char("] where r.starts(with: Array(prefix.utf8)) { return .values }
    return .message
  }

  private static func totalChanges(_ r: [UInt8]) -> Int? {
    let text = String(decoding: r, as: UTF8.self)
    guard let range = text.range(of: "total_changes:") else { return nil }
    return Int(text[range.upperBound...].trimmingCharacters(in: .whitespaces))
  }

  private static let errorPrefix = try! NSRegularExpression(pattern: #"^((Parse error|Runtime error|Error)( near line \d+)?|line \d+):\s*"#)

  private static func errorText(_ line: String) -> String {
    let range = NSRange(line.startIndex..., in: line)
    guard let m = errorPrefix.firstMatch(in: line, range: range), let r = Range(m.range, in: line) else { return line }
    return String(line[r.upperBound...])
  }

  enum Value {
    case null, integer(String), real(Double), text([UInt8]), blob([UInt8])
    var storageClass: String {
      switch self { case .null: return ""; case .integer: return "INTEGER"; case .real: return "REAL"; case .text: return "TEXT"; case .blob: return "BLOB" }
    }
  }

  private static func string(_ v: Value) -> String {
    switch v {
    case .text(let t), .blob(let t): return String(decoding: t, as: UTF8.self)
    case .integer(let s): return s
    case .real(let d): return String(d)
    case .null: return "NULL"
    }
  }

  /// One output record: comma-separated SQL literals and the expressions
  /// shells use for awkward text (unistr(…), replace(…, char(10)), ||).
  static func values(_ r: [UInt8]) throws -> [Value] {
    var p = 0
    var out: [Value] = []
    func bad() -> Error { SQLiteError(code: SQLITE_ERROR, message: "Couldn't read the sqlite3 shell's output near: " + String(decoding: r[min(p, r.count)...].prefix(60), as: UTF8.self)) }
    func peek(_ s: String) -> Bool { r[p...].starts(with: Array(s.utf8)) }
    func skipSpaces() { while p < r.count && r[p] == 0x20 { p += 1 } }

    func quoted() throws -> [UInt8] {
      guard p < r.count, r[p] == 0x27 else { throw bad() }
      p += 1
      var s: [UInt8] = []
      while p < r.count {
        if r[p] == 0x27 {
          if p + 1 < r.count && r[p + 1] == 0x27 { s.append(0x27); p += 2; continue }
          p += 1
          return s
        }
        s.append(r[p]); p += 1
      }
      throw bad()
    }

    func primary() throws -> Value {
      skipSpaces()
      guard p < r.count else { throw bad() }
      let c = r[p]
      if c == 0x27 { return .text(try quoted()) }
      if (c == UInt8(ascii: "x") || c == UInt8(ascii: "X")) && p + 1 < r.count && r[p + 1] == 0x27 {
        p += 1
        let hex = try quoted()
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.count / 2)
        var i = 0
        while i + 1 < hex.count {
          guard let b = UInt8(String(decoding: hex[i...i + 1], as: UTF8.self), radix: 16) else { throw bad() }
          bytes.append(b); i += 2
        }
        return .blob(bytes)
      }
      if peek("NULL") { p += 4; return .null }
      if peek("Inf") { p += 3; return .real(.infinity) }
      if peek("-Inf") { p += 4; return .real(-.infinity) }
      if c == UInt8(ascii: "-") || c == UInt8(ascii: "+") || (0x30...0x39).contains(c) {
        let start = p
        p += 1
        var real = false
        while p < r.count {
          let d = r[p]
          if (0x30...0x39).contains(d) { p += 1 }
          else if d == UInt8(ascii: ".") || d == UInt8(ascii: "e") || d == UInt8(ascii: "E") { real = true; p += 1 }
          else if (d == UInt8(ascii: "-") || d == UInt8(ascii: "+")) && (r[p - 1] == UInt8(ascii: "e") || r[p - 1] == UInt8(ascii: "E")) { p += 1 }
          else { break }
        }
        let text = String(decoding: r[start..<p], as: UTF8.self)
        if real { guard let d = Double(text) else { throw bad() }; return .real(d) }
        return .integer(text.hasPrefix("+") ? String(text.dropFirst()) : text)
      }
      // name(arguments)
      let start = p
      while p < r.count, (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(r[p]) || r[p] == UInt8(ascii: "_") { p += 1 }
      let name = String(decoding: r[start..<p], as: UTF8.self)
      guard !name.isEmpty, p < r.count, r[p] == UInt8(ascii: "(") else { throw bad() }
      p += 1
      var args: [Value] = []
      while true {
        args.append(try expression())
        skipSpaces()
        guard p < r.count else { throw bad() }
        if r[p] == UInt8(ascii: ",") { p += 1; continue }
        if r[p] == UInt8(ascii: ")") { p += 1; break }
        throw bad()
      }
      func bytes(_ v: Value) -> [UInt8] {
        switch v { case .text(let t), .blob(let t): return t; case .integer(let s): return Array(s.utf8); case .real(let d): return Array(String(d).utf8); case .null: return [] }
      }
      switch name {
      case "unistr":
        guard args.count == 1 else { throw bad() }
        return .text(try unescape(bytes(args[0])))
      case "char":
        var s = ""
        for a in args {
          guard case .integer(let n) = a, let code = UInt32(n), let scalar = Unicode.Scalar(code) else { throw bad() }
          s.unicodeScalars.append(scalar)
        }
        return .text(Array(s.utf8))
      case "replace":
        guard args.count == 3 else { throw bad() }
        let (whole, find, with) = (bytes(args[0]), bytes(args[1]), bytes(args[2]))
        guard !find.isEmpty else { return .text(whole) }
        var outBytes: [UInt8] = []
        var i = 0
        while i < whole.count {
          if whole[i...].starts(with: find) { outBytes += with; i += find.count } else { outBytes.append(whole[i]); i += 1 }
        }
        return .text(outBytes)
      default: throw bad()
      }
    }

    func expression() throws -> Value {
      var value = try primary()
      while true {
        skipSpaces()
        guard peek("||") else { return value }
        p += 2
        let next = try primary()
        switch (value, next) {
        case (.text(let a), .text(let b)): value = .text(a + b)
        default: throw bad()
        }
      }
    }

    while p < r.count {
      out.append(try expression())
      skipSpaces()
      if p < r.count {
        guard r[p] == UInt8(ascii: ",") else { throw bad() }
        p += 1
      }
    }
    return out
  }

  /// unistr()'s escapes: \XXXX, \uXXXX, \+XXXXXX, \UXXXXXXXX and \\.
  private static func unescape(_ s: [UInt8]) throws -> [UInt8] {
    var out = ""
    var i = 0
    func scalar(_ digits: Int) throws {
      guard i + digits <= s.count, let code = UInt32(String(decoding: s[i..<i + digits], as: UTF8.self), radix: 16),
            let u = Unicode.Scalar(code) else { throw SQLiteError(code: SQLITE_ERROR, message: "Couldn't read a unistr() escape.") }
      out.unicodeScalars.append(u); i += digits
    }
    var run: [UInt8] = []
    func flush() { if !run.isEmpty { out += String(decoding: run, as: UTF8.self); run = [] } }
    while i < s.count {
      guard s[i] == UInt8(ascii: "\\") else { run.append(s[i]); i += 1; continue }
      flush()
      i += 1
      guard i < s.count else { break }
      switch s[i] {
      case UInt8(ascii: "\\"): out += "\\"; i += 1
      case UInt8(ascii: "u"): i += 1; try scalar(4)
      case UInt8(ascii: "U"): i += 1; try scalar(8)
      case UInt8(ascii: "+"): i += 1; try scalar(6)
      default: try scalar(4)
      }
    }
    flush()
    return Array(out.utf8)
  }
}
