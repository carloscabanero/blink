import Foundation
import CommonCrypto
import CryptoKit
import Security

// A small PostgreSQL client speaking the v3 wire protocol directly, like
// MySQLClient: no libpq, so it runs in Wink on macOS and Blink on iOS.
// Platform-neutral: keep this file identical in both hosts.
//
// Blocking by design: one client per session, used from one serial queue.
// It reuses MySQLClient.swift's transports (TCP, TLS over any stream, SSH
// channels). Close the transport from another thread to unblock it.
//
// Sign-in: trust, cleartext, md5 and SCRAM-SHA-256 (without channel binding).
// Queries use the simple query protocol, so results arrive as text.

enum PostgresError: LocalizedError {
  case server(code: String, message: String, detail: String?, hint: String?)
  case protocolError(String)

  var errorDescription: String? {
    switch self {
    case .server(let code, let message, let detail, let hint):
      return ([message, detail, hint.map { "Hint: " + $0 }].compactMap { $0 }.joined(separator: " ")) + " (\(code))"
    case .protocolError(let m): return "PostgreSQL protocol error: \(m)"
    }
  }

  /// The SQLSTATE of a server error, e.g. 3D000 (no such database).
  var code: String? { if case .server(let code, _, _, _) = self { return code }; return nil }
}

struct PostgresConnectOptions {
  var host: String
  var user: String
  var password: String
  var database: String
  var ssl: Bool
  var applicationName = "Database Workbench"
}

/// One PostgreSQL session. Not thread-safe: use it from one queue, except close().
final class PostgresClient {
  struct Column {
    var name: String, tableOID: UInt32, typeOID: UInt32, typeModifier: Int32
  }

  struct Result {
    var columns: [Column] = []
    var rows: [[Any]] = []
    var truncated = false
    var affected = 0
    /// The command tag, e.g. "INSERT 0 1" or "SELECT 3".
    var command = ""
  }

  private(set) var transport: MySQLTransport
  /// Server parameters it reports: server_version, standard_conforming_strings, …
  private(set) var parameters: [String: String] = [:]
  private(set) var processID: UInt32 = 0
  private(set) var secretKey: UInt32 = 0
  /// I (idle), T (in a transaction) or E (in a failed transaction).
  private(set) var transactionStatus: UInt8 = UInt8(ascii: "I")
  private var buffer = [UInt8](repeating: 0, count: 64 * 1024)
  private var bufferStart = 0, bufferEnd = 0
  private var tableNames: [UInt32: String] = [:]

  var serverVersion: String { parameters["server_version"] ?? "" }

  init(transport: MySQLTransport, options: PostgresConnectOptions) throws {
    self.transport = transport
    try startup(options)
  }

  func close() { transport.close() }

  /// Sends Terminate and closes.
  func quit() {
    try? send(UInt8(ascii: "X"), [])
    transport.close()
  }

  // MARK: Messages

  private func fill(_ count: Int) throws {
    if bufferEnd - bufferStart >= count { return }
    if bufferStart > 0 {
      buffer.replaceSubrange(0..<(bufferEnd - bufferStart), with: buffer[bufferStart..<bufferEnd])
      bufferEnd -= bufferStart
      bufferStart = 0
    }
    if buffer.count < count { buffer += [UInt8](repeating: 0, count: count - buffer.count) }
    while bufferEnd - bufferStart < count {
      let n = try buffer.withUnsafeMutableBytes { raw in
        try transport.read(UnsafeMutableRawBufferPointer(rebasing: raw[bufferEnd...]))
      }
      if n == 0 { throw MySQLError.closed }
      bufferEnd += n
    }
  }

  private func take(_ count: Int) throws -> ArraySlice<UInt8> {
    try fill(count)
    defer { bufferStart += count }
    return buffer[bufferStart..<(bufferStart + count)]
  }

  private func readMessage() throws -> (type: UInt8, body: [UInt8]) {
    let header = try take(5)
    let type = header[header.startIndex]
    let length = Int(bigEndian32(header.dropFirst()))
    guard length >= 4, length < 1 << 30 else { throw PostgresError.protocolError("Invalid message length \(length).") }
    let body = Array(try take(length - 4))
    if buffer.count > 1 << 20 && bufferStart == bufferEnd {   // drop a big row's buffer
      buffer = [UInt8](repeating: 0, count: 64 * 1024); bufferStart = 0; bufferEnd = 0
    }
    return (type, body)
  }

  /// A message: type byte (nil for startup-style messages), length, body.
  private func send(_ type: UInt8?, _ body: [UInt8]) throws {
    var data = [UInt8]()
    data.reserveCapacity(body.count + 5)
    if let type { data.append(type) }
    data += int32(UInt32(body.count + 4))
    data += body
    try data.withUnsafeBytes { try transport.write($0) }
  }

  // MARK: Startup and authentication

  private func startup(_ options: PostgresConnectOptions) throws {
    if options.ssl {
      try send(nil, int32(80877103))                  // SSLRequest
      let answer = try take(1).first
      guard answer == UInt8(ascii: "S") else { throw MySQLError.io("The server doesn't support SSL/TLS connections.") }
      transport = try TLSTransport(over: transport, host: options.host)
    }
    var body = int32(196608)                          // protocol 3.0
    for (key, value) in [("user", options.user), ("database", options.database), ("application_name", options.applicationName),
                         ("client_encoding", "UTF8"), ("DateStyle", "ISO")] where !value.isEmpty {
      body += cString(key) + cString(value)
    }
    body.append(0)
    try send(nil, body)

    var scram: Scram?
    while true {
      let (type, body) = try readMessage()
      var r = PostgresReader(body)
      switch type {
      case UInt8(ascii: "R"):
        let code = r.uint32()
        switch code {
        case 0: break                                 // AuthenticationOk
        case 3:                                       // cleartext
          try send(UInt8(ascii: "p"), cString(options.password))
        case 5:                                       // md5
          let salt = Array(r.bytes(4))
          let inner = md5Hex(Array((options.password + options.user).utf8))
          try send(UInt8(ascii: "p"), cString("md5" + md5Hex(Array(inner.utf8) + salt)))
        case 10:                                      // SASL
          var mechanisms: [String] = []
          while !r.atEnd { let m = r.cString(); if m.isEmpty { break }; mechanisms.append(m) }
          guard mechanisms.contains("SCRAM-SHA-256") else {
            throw PostgresError.protocolError("The server asks for \(mechanisms.joined(separator: ", ")), which isn't supported.")
          }
          let s = Scram(password: options.password)
          scram = s
          let first = Array(s.clientFirst.utf8)
          try send(UInt8(ascii: "p"), cString("SCRAM-SHA-256") + int32(UInt32(first.count)) + first)
        case 11:                                      // SASLContinue
          guard let s = scram else { throw PostgresError.protocolError("Unexpected SASL message.") }
          try send(UInt8(ascii: "p"), Array(try s.clientFinal(serverFirst: String(decoding: r.rest(), as: UTF8.self)).utf8))
        case 12:                                      // SASLFinal
          guard let s = scram, s.verify(serverFinal: String(decoding: r.rest(), as: UTF8.self)) else {
            throw PostgresError.protocolError("The server's SCRAM signature didn't match.")
          }
        case 2, 7, 9: throw PostgresError.protocolError("Kerberos, GSSAPI and SSPI sign-in aren't supported.")
        default: throw PostgresError.protocolError("Unsupported authentication method \(code).")
        }
      case UInt8(ascii: "S"): parameter(&r)
      case UInt8(ascii: "K"): processID = r.uint32(); secretKey = r.uint32()
      case UInt8(ascii: "E"): throw error(&r)
      case UInt8(ascii: "N"), UInt8(ascii: "v"): break  // notice, protocol negotiation
      case UInt8(ascii: "Z"): transactionStatus = r.byte(); return
      default: throw PostgresError.protocolError("Unexpected message \(Character(UnicodeScalar(type))) while signing in.")
      }
    }
  }

  private func parameter(_ r: inout PostgresReader) {
    let key = r.cString()
    parameters[key] = r.cString()
  }

  private func error(_ r: inout PostgresReader) -> PostgresError {
    var fields: [UInt8: String] = [:]
    while !r.atEnd {
      let field = r.byte()
      if field == 0 { break }
      fields[field] = r.cString()
    }
    return .server(code: fields[UInt8(ascii: "C")] ?? "", message: fields[UInt8(ascii: "M")] ?? "Unknown error",
                   detail: fields[UInt8(ascii: "D")], hint: fields[UInt8(ascii: "H")])
  }

  // MARK: Queries

  /// Runs a simple query (one or more statements). Returns the last result
  /// that has columns, otherwise the last one.
  func query(_ sql: String, maxRows: Int = .max, maxCell: Int = .max, maxBytes: Int = 48 << 20) throws -> Result {
    guard !sql.utf8.contains(0) else { throw PostgresError.protocolError("Queries can't contain NUL characters.") }
    try send(UInt8(ascii: "Q"), cString(sql))
    var results: [Result] = []
    var current: Result?
    var failure: PostgresError?
    var bytes = 0
    while true {
      let (type, body) = try readMessage()
      var r = PostgresReader(body)
      switch type {
      case UInt8(ascii: "T"):
        var result = Result()
        let count = Int(r.uint16())
        for _ in 0..<count {
          let name = r.cString()
          let table = r.uint32()
          _ = r.uint16()                              // attribute number
          let typeOID = r.uint32()
          _ = r.uint16()                              // type length
          let modifier = Int32(bitPattern: r.uint32())
          _ = r.uint16()                              // format
          result.columns.append(Column(name: name, tableOID: table, typeOID: typeOID, typeModifier: modifier))
        }
        current = result
      case UInt8(ascii: "D"):
        guard current != nil else { continue }
        if current!.rows.count >= maxRows || bytes > maxBytes { current!.truncated = true; continue }   // drain
        let count = Int(r.uint16())
        var row = [Any]()
        row.reserveCapacity(count)
        for _ in 0..<count {
          let length = Int32(bitPattern: r.uint32())
          if length < 0 { row.append(NSNull()); bytes += 4; continue }
          row.append(MySQLClient.value(r.bytes(Int(length)), binary: false, maxCell: maxCell))
          bytes += min(Int(length), maxCell) + 4
        }
        current!.rows.append(row)
      case UInt8(ascii: "C"):
        var result = current ?? Result()
        result.command = r.cString()
        let words = result.command.split(separator: " ")
        if let verb = words.first, ["INSERT", "UPDATE", "DELETE", "SELECT", "MOVE", "FETCH", "COPY", "MERGE"].contains(String(verb)) {
          result.affected = Int(words.last ?? "") ?? 0
        }
        results.append(result)
        current = nil
      case UInt8(ascii: "I"):                         // empty query
        results.append(Result())
      case UInt8(ascii: "E"):
        failure = failure ?? error(&r)
      case UInt8(ascii: "S"): parameter(&r)
      case UInt8(ascii: "G"):                         // COPY FROM STDIN: refuse
        try send(UInt8(ascii: "f"), cString("COPY FROM STDIN isn't supported here."))
      case UInt8(ascii: "N"), UInt8(ascii: "A"), UInt8(ascii: "H"), UInt8(ascii: "d"), UInt8(ascii: "c"), UInt8(ascii: "W"):
        break                                         // notices, notifications, COPY TO STDOUT data
      case UInt8(ascii: "Z"):
        transactionStatus = r.byte()
        if let failure { throw failure }
        return results.last(where: { !$0.columns.isEmpty }) ?? results.last ?? Result()
      default:
        throw PostgresError.protocolError("Unexpected message \(Character(UnicodeScalar(type))).")
      }
    }
  }

  /// Names of the tables result columns come from (empty when not a plain column).
  func tableNames(_ columns: [Column]) -> [String] {
    let unknown = Set(columns.map(\.tableOID)).filter { $0 != 0 && tableNames[$0] == nil }
    if !unknown.isEmpty, transactionStatus != UInt8(ascii: "E"),
       let r = try? query("SELECT oid, relname FROM pg_catalog.pg_class WHERE oid IN (\(unknown.map(String.init).joined(separator: ",")))") {
      for row in r.rows { if let oid = UInt32(row[0] as? String ?? ""), let name = row[1] as? String { tableNames[oid] = name } }
    }
    return columns.map { tableNames[$0.tableOID] ?? "" }
  }

  static func typeName(_ oid: UInt32) -> String {
    switch oid {
    case 16: return "BOOL"; case 17: return "BYTEA"; case 18: return "CHAR"; case 19: return "NAME"; case 20: return "INT8"
    case 21: return "INT2"; case 23: return "INT4"; case 25: return "TEXT"; case 26: return "OID"; case 114: return "JSON"
    case 142: return "XML"; case 600: return "POINT"; case 650: return "CIDR"; case 700: return "FLOAT4"; case 701: return "FLOAT8"
    case 790: return "MONEY"; case 829: return "MACADDR"; case 869: return "INET"; case 1042: return "BPCHAR"; case 1043: return "VARCHAR"
    case 1082: return "DATE"; case 1083: return "TIME"; case 1114: return "TIMESTAMP"; case 1184: return "TIMESTAMPTZ"
    case 1186: return "INTERVAL"; case 1266: return "TIMETZ"; case 1560: return "BIT"; case 1562: return "VARBIT"
    case 1700: return "NUMERIC"; case 2950: return "UUID"; case 3802: return "JSONB"; case 3614: return "TSVECTOR"
    case 1000, 1005, 1007, 1016, 1009, 1015, 1021, 1022, 1231, 2951, 3807, 199, 1115, 1182, 1185: return "ARRAY"
    default: return "UNKNOWN"
    }
  }

  // MARK: Cancel

  /// Asks the server to cancel the running query of the session `processID`
  /// with `secretKey`, over a new connection to the same server.
  static func cancel(over transport: MySQLTransport, processID: UInt32, secretKey: UInt32) throws {
    let message = int32(16) + int32(80877102) + int32(processID) + int32(secretKey)
    try message.withUnsafeBytes { try transport.write($0) }
    var byte = [UInt8](repeating: 0, count: 1)
    _ = try? byte.withUnsafeMutableBytes { try transport.read($0) }   // the server closes when done
    transport.close()
  }

  // MARK: Literals

  /// A SQL literal for a bound parameter (strings are quoted and escaped).
  func literal(_ value: Any) throws -> String {
    switch value {
    case is NSNull: return "NULL"
    case let n as NSNumber:
      if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "TRUE" : "FALSE" }
      return n.stringValue
    case let s as String: return try quote(s)
    default: return try quote(String(describing: value))
    }
  }

  func quote(_ s: String) throws -> String {
    guard !s.unicodeScalars.contains("\0") else { throw PostgresError.protocolError("PostgreSQL text can't contain NUL characters.") }
    if parameters["standard_conforming_strings"] == "off" {
      return "E'" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "''") + "'"
    }
    return "'" + s.replacingOccurrences(of: "'", with: "''") + "'"
  }

  /// Replaces each `?` outside strings, identifiers, dollar quotes and
  /// comments with a literal. Only called with parameters.
  func bind(_ sql: String, _ params: [Any]) throws -> String {
    if params.isEmpty { return sql }
    let s = Array(sql.unicodeScalars)
    var out = String.UnicodeScalarView()
    var i = 0, used = 0
    func copy(to end: Int) { while i < min(end, s.count) { out.append(s[i]); i += 1 } }
    func isWord(_ c: Unicode.Scalar) -> Bool { c.properties.isAlphabetic || c == "_" || ("0"..."9").contains(c) }
    while i < s.count {
      let c = s[i]
      if c == "'" {
        let escapes = i > 0 && (s[i - 1] == "E" || s[i - 1] == "e") && (i < 2 || !isWord(s[i - 2]))
        out.append(c); i += 1
        while i < s.count {
          if escapes && s[i] == "\\" && i + 1 < s.count { copy(to: i + 2); continue }
          if s[i] == "'" { if i + 1 < s.count && s[i + 1] == "'" { copy(to: i + 2); continue }; copy(to: i + 1); break }
          copy(to: i + 1)
        }
      } else if c == "\"" {
        out.append(c); i += 1
        while i < s.count {
          if s[i] == "\"" { if i + 1 < s.count && s[i + 1] == "\"" { copy(to: i + 2); continue }; copy(to: i + 1); break }
          copy(to: i + 1)
        }
      } else if c == "$", i == 0 || !isWord(s[i - 1]), let tagEnd = (i + 1..<s.count).first(where: { s[$0] == "$" || !isWord(s[$0]) }),
                s[tagEnd] == "$", tagEnd == i + 1 || !("0"..."9").contains(s[i + 1]) {
        let tag = Array(s[i...tagEnd])
        copy(to: tagEnd + 1)
        while i < s.count && !(s[i] == "$" && i + tag.count <= s.count && Array(s[i..<(i + tag.count)]) == tag) { copy(to: i + 1) }
        copy(to: i + tag.count)
      } else if c == "-" && i + 1 < s.count && s[i + 1] == "-" {
        while i < s.count && s[i] != "\n" { copy(to: i + 1) }
      } else if c == "/" && i + 1 < s.count && s[i + 1] == "*" {
        var depth = 0
        repeat {
          if s[i] == "/" && i + 1 < s.count && s[i + 1] == "*" { depth += 1; copy(to: i + 2) }
          else if s[i] == "*" && i + 1 < s.count && s[i + 1] == "/" { depth -= 1; copy(to: i + 2) }
          else { copy(to: i + 1) }
        } while depth > 0 && i < s.count
      } else if c == "?" {
        guard used < params.count else { throw PostgresError.protocolError("The statement has more ? placeholders than values.") }
        out.append(contentsOf: try literal(params[used]).unicodeScalars); used += 1; i += 1
      } else { out.append(c); i += 1 }
    }
    guard used == params.count else { throw PostgresError.protocolError("The statement has fewer ? placeholders than values.") }
    return String(out)
  }
}

// MARK: - SCRAM-SHA-256 (RFC 5802 / 7677), without channel binding

private final class Scram {
  let password: String
  let nonce: String
  let clientFirstBare: String
  var clientFirst: String { "n,," + clientFirstBare }
  private var expectedServerSignature: [UInt8] = []

  init(password: String) {
    self.password = password
    var random = [UInt8](repeating: 0, count: 18)
    _ = SecRandomCopyBytes(kSecRandomDefault, random.count, &random)
    nonce = Data(random).base64EncodedString()
    clientFirstBare = "n=,r=" + nonce   // PostgreSQL takes the user from the startup message
  }

  func clientFinal(serverFirst: String) throws -> String {
    var fields: [Character: String] = [:]
    for part in serverFirst.split(separator: ",") where part.count >= 2 {
      fields[part.first!] = String(part.dropFirst(2))
    }
    guard let serverNonce = fields["r"], serverNonce.hasPrefix(nonce), let saltText = fields["s"],
          let salt = Data(base64Encoded: saltText), let iterations = Int(fields["i"] ?? ""), iterations > 0 else {
      throw PostgresError.protocolError("Unreadable SCRAM challenge.")
    }
    let salted = pbkdf2SHA256(password: Array(password.utf8), salt: Array(salt), iterations: iterations)
    let clientKey = hmacSHA256(key: salted, Array("Client Key".utf8))
    let storedKey = Array(SHA256.hash(data: clientKey))
    let withoutProof = "c=biws,r=" + serverNonce
    let authMessage = Array((clientFirstBare + "," + serverFirst + "," + withoutProof).utf8)
    let signature = hmacSHA256(key: storedKey, authMessage)
    let proof = zip(clientKey, signature).map { $0 ^ $1 }
    expectedServerSignature = hmacSHA256(key: hmacSHA256(key: salted, Array("Server Key".utf8)), authMessage)
    return withoutProof + ",p=" + Data(proof).base64EncodedString()
  }

  func verify(serverFinal: String) -> Bool {
    guard let v = serverFinal.split(separator: ",").first(where: { $0.hasPrefix("v=") }),
          let signature = Data(base64Encoded: String(v.dropFirst(2))) else { return false }
    return Array(signature) == expectedServerSignature
  }
}

private func hmacSHA256(key: [UInt8], _ data: [UInt8]) -> [UInt8] {
  Array(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
}

private func pbkdf2SHA256(password: [UInt8], salt: [UInt8], iterations: Int) -> [UInt8] {
  var out = [UInt8](repeating: 0, count: 32)
  password.withUnsafeBufferPointer { p in
    _ = p.withMemoryRebound(to: Int8.self) { chars in
      CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), chars.baseAddress, password.count, salt, salt.count,
                           CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(iterations), &out, out.count)
    }
  }
  return out
}

private func md5Hex(_ data: [UInt8]) -> String {
  Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

// MARK: - Encoding helpers

private func int32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
private func cString(_ s: String) -> [UInt8] { Array(s.utf8) + [0] }
private func bigEndian32(_ b: ArraySlice<UInt8>) -> UInt32 {
  let i = b.startIndex
  return UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3])
}

private struct PostgresReader {
  let data: [UInt8]
  var i = 0
  init(_ data: [UInt8]) { self.data = data }
  var atEnd: Bool { i >= data.count }
  mutating func byte() -> UInt8 { defer { i += 1 }; return i < data.count ? data[i] : 0 }
  mutating func bytes(_ n: Int) -> ArraySlice<UInt8> {
    let end = min(data.count, i + max(0, n))
    defer { i = end }
    return data[min(i, end)..<end]
  }
  mutating func rest() -> ArraySlice<UInt8> { bytes(data.count - i) }
  mutating func uint16() -> UInt16 { UInt16(byte()) << 8 | UInt16(byte()) }
  mutating func uint32() -> UInt32 { UInt32(uint16()) << 16 | UInt32(uint16()) }
  mutating func cString() -> String {
    let start = min(i, data.count)
    while i < data.count && data[i] != 0 { i += 1 }
    defer { i += 1 }
    return String(decoding: data[start..<min(i, data.count)], as: UTF8.self)
  }
}
