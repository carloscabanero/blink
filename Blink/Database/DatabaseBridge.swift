import Foundation
import Security

// The `blink.database` API for one app tab, shared by Wink (macOS) and Blink
// (iOS): MySQL/MariaDB (MySQLClient.swift), PostgreSQL (PostgresClient.swift)
// and SQLite (SQLiteClient.swift: files here, or through sqlite3 on an SSH
// host). Platform-neutral: keep these files
// identical in both hosts. Each host supplies dialogs (DatabaseHostUI) and
// SSH tunnels (DatabaseTunnel).
//
// Connections are edited in native dialogs and passwords live in the
// Keychain; neither reaches the app's web view. An app sees only the
// connections it saved.

/// Native dialogs. Every call may suspend while the person answers.
@MainActor protocol DatabaseHostUI: AnyObject {
  /// The connection form. Returns the edited connection and the password
  /// field's text, or nil when cancelled. `problem` explains a failed save.
  func editConnection(_ draft: DatabaseConnection, password: String?, hasSavedPassword: Bool, title: String,
                      problem: String?, sshHosts: [DatabaseSSHHost]) async -> (connection: DatabaseConnection, password: String)?
  func askForURL(prefill: String, problem: String?) async -> String?
  func confirmRemove(_ connection: DatabaseConnection) async -> Bool
  /// nil cancels; true copies the URL with its password.
  func askIncludePassword(_ connection: DatabaseConnection) async -> Bool?
  func setClipboard(_ text: String)
  func clipboard() -> String?
}

/// An SSH connection that opens channels to host:port as seen from the server.
protocol DatabaseTunnel: AnyObject {
  var isAlive: Bool { get }
  /// Called on a background queue; may block.
  func openStream(host: String, port: Int) throws -> MySQLTransport
  /// Runs `command` on the server (for SQLite over SSH): writes go to its
  /// input, reads return its output (stdout and stderr). Called on a
  /// background queue; may block.
  func openCommand(_ command: String) throws -> MySQLTransport
  func close()
}

struct DatabaseHostEnvironment {
  var storeURL: URL
  var keychainService: String
  var sshHosts: () -> [DatabaseSSHHost]
  /// Opens an SSH connection to an alias or user@host[:port].
  var openTunnel: (_ destination: String) async throws -> DatabaseTunnel
  var localSocketFallback: String? = nil
}

struct DatabaseFailure: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

@MainActor final class DatabaseBridge {
  private let appName: String
  private let owner: String
  private let environment: DatabaseHostEnvironment
  private weak var ui: DatabaseHostUI?
  private let keychain: DatabaseKeychain

  private var closed = false
  private var active: DatabaseConnection?
  private var activePassword = ""
  private var tunnel: DatabaseTunnel?
  private let session = DatabaseSession()
  private var currentDatabase = ""
  private var busy = false
  private var waiting: [CheckedContinuation<Void, Never>] = []

  init(appName: String, owner: String, environment: DatabaseHostEnvironment, ui: DatabaseHostUI) {
    self.appName = appName
    self.owner = owner
    self.environment = environment
    self.ui = ui
    self.keychain = DatabaseKeychain(service: environment.keychainService)
  }

  static let capabilities = ["database"]

  func close() {
    closed = true
    disconnect()
    for waiter in waiting { waiter.resume() }
    waiting = []
  }

  private func disconnect() {
    session.closeClient()
    tunnel?.close(); tunnel = nil
    active = nil; activePassword = ""; currentDatabase = ""
  }

  // MARK: - Methods

  func call(_ method: String, _ args: [String: Any]) async throws -> Any {
    guard !closed else { throw DatabaseFailure("This app tab has closed.") }
    guard let ui else { throw DatabaseFailure("This app tab has closed.") }
    switch method {
    case "database.connections":
      return load().filter { $0.owner == owner }
        .sorted { ($0.lastUsed ?? .distantPast, $1.title) > ($1.lastUsed ?? .distantPast, $0.title) }
        .map { $0.json(hasPassword: keychain.has($0.id)) }
    case "database.sshHosts":
      return environment.sshHosts().map(\.alias)
    case "database.edit":
      let existing = try (args["id"] as? String).map(connection)
      guard let saved = try await edit(existing, password: nil, title: existing == nil ? "New Connection" : "Edit Connection") else { return NSNull() }
      return saved.json(hasPassword: keychain.has(saved.id))
    case "database.importURL":
      guard let saved = try await importURL(ui) else { return NSNull() }
      return saved.json(hasPassword: keychain.has(saved.id))
    case "database.duplicate":
      var copy = try connection(args["id"] as? String ?? "")
      let password = keychain.get(copy.id)
      copy.id = UUID().uuidString; copy.name = copy.title + " copy"; copy.lastUsed = nil
      try save(copy, password: password)
      return copy.json(hasPassword: password != nil)
    case "database.remove":
      let existing = try connection(args["id"] as? String ?? "")
      guard await ui.confirmRemove(existing) else { return false }
      store(load().filter { $0.id != existing.id })
      keychain.delete(existing.id)
      return true
    case "database.copyURL":
      let existing = try connection(args["id"] as? String ?? "")
      let password = keychain.get(existing.id)
      var include = false
      if password != nil {
        guard let choice = await ui.askIncludePassword(existing) else { return false }
        include = choice
      }
      ui.setClipboard(DatabaseURL.format(existing, password: include ? password : nil))
      return true
    case "database.open":
      return try await open(connection(args["id"] as? String ?? ""))
    case "database.connect":
      // v0.2 API: pick a connection in a dialog and open it.
      guard let picked = try await edit(nil, password: nil, title: "Connect to a Database") else { return false }
      _ = try await open(picked)
      return true
    case "database.status":
      guard let active else { return ["connected": false] }
      return ["connected": true, "connection": active.json(hasPassword: !activePassword.isEmpty), "database": currentDatabase, "busy": busy]
    case "database.disconnect":
      await acquire(); defer { release() }
      disconnect()
      return true
    case "database.cancel":
      await cancel()
      return true
    case "database.query":
      guard let sql = args["sql"] as? String, !sql.isEmpty, sql.utf8.count <= 4 << 20 else {
        throw DatabaseFailure("Enter a query of up to 4 MiB.")
      }
      let params = args["params"] as? [Any] ?? []
      let maxRows = min(max(args["maxRows"] as? Int ?? 1000, 1), 50000)
      let maxCell = min(max(args["maxCell"] as? Int ?? 65536, 256), 16 << 20)
      return try await run { [session] readOnly in try session.query(sql, params: params, maxRows: maxRows, maxCell: maxCell, readOnly: readOnly) }
    case "database.execute":
      guard let statements = args["statements"] as? [[String: Any]], statements.count <= 10000 else {
        throw DatabaseFailure("Send up to 10,000 statements.")
      }
      let list = statements.map { (sql: $0["sql"] as? String ?? "", params: $0["params"] as? [Any] ?? []) }
      return try await run { [session] readOnly in try session.execute(list, readOnly: readOnly) }
    default:
      throw DatabaseFailure("Unsupported database method.")
    }
  }

  // MARK: - Saved connections

  func load() -> [DatabaseConnection] {
    guard let data = try? Data(contentsOf: environment.storeURL) else { return [] }
    let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
    return (try? decoder.decode([DatabaseConnection].self, from: data)) ?? []
  }

  private func store(_ connections: [DatabaseConnection]) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    guard let data = try? encoder.encode(connections) else { return }
    let url = environment.storeURL
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                             attributes: [.posixPermissions: 0o700])
    try? data.write(to: url, options: [.atomic])
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  }

  private func connection(_ id: String) throws -> DatabaseConnection {
    guard let found = load().first(where: { $0.id == id && $0.owner == owner }) else {
      throw DatabaseFailure("That connection no longer exists.")
    }
    return found
  }

  private func save(_ connection: DatabaseConnection, password: String?) throws {
    var c = connection
    c.owner = owner
    if let password {
      if password.isEmpty { keychain.delete(c.id) } else { try keychain.set(password, for: c.id) }
    }
    store(load().filter { $0.id != c.id } + [c])
  }

  private func touch(_ id: String) {
    var all = load()
    if let i = all.firstIndex(where: { $0.id == id }) { all[i].lastUsed = Date(); store(all) }
  }

  // MARK: - Dialogs

  private func importURL(_ ui: DatabaseHostUI) async throws -> DatabaseConnection? {
    var text = ui.clipboard().flatMap { DatabaseURL.looksLikeURL($0) ? $0.trimmingCharacters(in: .whitespacesAndNewlines) : nil } ?? ""
    var problem: String?
    while true {
      guard let entered = await ui.askForURL(prefill: text, problem: problem), !closed else { return nil }
      text = entered
      do {
        let parsed = try DatabaseURL.parse(entered, sshHosts: environment.sshHosts())
        return try await edit(parsed.connection, password: parsed.password, title: "Import Connection", isNew: true)
      } catch let error as DatabaseURL.Failure {
        problem = error.localizedDescription
      }
    }
  }

  private func edit(_ existing: DatabaseConnection?, password: String?, title: String, isNew: Bool? = nil) async throws -> DatabaseConnection? {
    let creating = isNew ?? (existing == nil)
    var draft = existing ?? DatabaseConnection()
    var typed = password
    var problem: String?
    while true {
      guard let ui, let answer = await ui.editConnection(draft, password: typed, hasSavedPassword: !creating && keychain.has(draft.id),
                                                         title: title, problem: problem, sshHosts: environment.sshHosts()),
            !closed else { return nil }
      draft = answer.connection
      typed = answer.password
      if let p = draft.problem { problem = p; continue }
      // A blank password keeps the saved one when editing.
      try save(draft, password: answer.password.isEmpty && !creating ? nil : answer.password)
      return draft
    }
  }

  // MARK: - Session

  /// One statement at a time per tab; later calls wait their turn.
  private func acquire() async {
    if !busy { busy = true; return }
    await withCheckedContinuation { waiting.append($0) }   // busy stays true: handed over
  }

  private func release() {
    if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
  }

  private func open(_ connection: DatabaseConnection) async throws -> Any {
    await acquire(); defer { release() }
    guard !closed else { throw DatabaseFailure("This app tab has closed.") }
    disconnect()
    let password = keychain.get(connection.id) ?? ""
    let info = try await start(connection, password: password, database: connection.database)
    active = connection
    activePassword = password
    touch(connection.id)
    return ["connection": connection.json(hasPassword: !password.isEmpty), "version": info.version,
            "database": info.database.isEmpty ? NSNull() : info.database, "thread": info.thread]
  }

  /// Opens the tunnel (if needed) and a session on `database`.
  private func start(_ c: DatabaseConnection, password: String, database: String) async throws -> DatabaseSession.Info {
    if !c.ssh.isEmpty, tunnel?.isAlive != true {
      tunnel?.close()
      tunnel = nil
      tunnel = try await environment.openTunnel(c.ssh)
    }
    let endpoint = DatabaseSession.Endpoint(connection: c, password: password, tunnel: tunnel,
                                            localSocketFallback: environment.localSocketFallback)
    let info = try await session.connect(endpoint, database: database)
    guard !closed else { session.closeClient(); throw DatabaseFailure("This app tab has closed.") }
    currentDatabase = info.database
    return info
  }

  private func run(_ work: @escaping (_ readOnly: Bool) throws -> [String: Any]) async throws -> Any {
    await acquire(); defer { release() }
    guard !closed else { throw DatabaseFailure("This app tab has closed.") }
    guard let active else { throw DatabaseFailure("Open a connection first.") }
    var reconnected = false
    if !session.isConnected || tunnel.map({ !$0.isAlive }) == true {
      // Stopped (cancel), dropped, or the tunnel closed: reconnect to the
      // database the session had selected.
      session.closeClient()
      _ = try await start(active, password: activePassword, database: currentDatabase.isEmpty ? active.database : currentDatabase)
      reconnected = true
    }
    var reply = try await session.perform { try work(active.readOnly) }
    if reconnected { reply["reconnected"] = true }
    if let database = reply.removeValue(forKey: "_database") as? String { currentDatabase = database }
    return reply
  }

  /// Asks the server to stop the running statement from a second connection;
  /// if that doesn't work quickly, drops the session (the next query reconnects).
  private func cancel() async {
    guard busy, active != nil else { return }
    let stopped = await session.killRunningQuery()
    if stopped {
      try? await Task.sleep(nanoseconds: 2_000_000_000)
      guard session.isRunning else { return }
    }
    session.closeClient()
  }
}

// MARK: - Clients

/// One database session (MySQL, PostgreSQL or SQLite), used from one serial
/// queue; close() may come from another thread.
protocol DatabaseClient: AnyObject {
  var serverVersion: String { get }
  /// The server's id for the session (MySQL thread, PostgreSQL backend pid).
  var sessionID: Int { get }
  /// One statement (PostgreSQL and SQLite: possibly several) as the reply an app sees.
  func run(_ sql: String, params: [Any], maxRows: Int, maxCell: Int) throws -> [String: Any]
  /// The selected database: MySQL's DATABASE(), PostgreSQL's current_database(), SQLite's main.
  func currentDatabase() throws -> String
  func close()
}

extension DatabaseClient {
  func run(_ sql: String, params: [Any] = []) throws -> [String: Any] { try run(sql, params: params, maxRows: 1000, maxCell: 65536) }
}

private func reply(columns: [[String: Any]], rows: [[Any]], truncated: Bool, affected: Int, insertID: String?) -> [String: Any] {
  columns.isEmpty
    ? ["columns": [Any](), "rows": [Any](), "truncated": false, "affected": affected, "insertId": insertID ?? NSNull()]
    : ["columns": columns, "rows": rows, "truncated": truncated]
}

extension MySQLClient: DatabaseClient {
  var sessionID: Int { Int(connectionID) }
  func run(_ sql: String, params: [Any], maxRows: Int, maxCell: Int) throws -> [String: Any] {
    let r = try query(try bind(sql, params), maxRows: maxRows, maxCell: maxCell)
    return reply(columns: r.columns.map { ["name": $0.name, "table": $0.table, "type": Self.typeName($0.type), "length": $0.length, "flags": Self.flagNames($0.flags)] },
                 rows: r.rows, truncated: r.truncated, affected: Int(r.affected), insertID: r.insertID == 0 ? nil : String(r.insertID))
  }
  func currentDatabase() throws -> String { try query("SELECT DATABASE()").rows.first?.first as? String ?? "" }
}

extension PostgresClient: DatabaseClient {
  var sessionID: Int { Int(processID) }
  func run(_ sql: String, params: [Any], maxRows: Int, maxCell: Int) throws -> [String: Any] {
    let r = try query(try bind(sql, params), maxRows: maxRows, maxCell: maxCell)
    let tables = tableNames(r.columns)
    return reply(columns: r.columns.enumerated().map { i, c in
                   ["name": c.name, "table": tables[i], "type": Self.typeName(c.typeOID), "length": Int(c.typeModifier), "flags": [String]()] },
                 rows: r.rows, truncated: r.truncated, affected: r.affected, insertID: nil)
  }
  func currentDatabase() throws -> String { try query("SELECT current_database()").rows.first?.first as? String ?? "" }
}

extension RemoteSQLiteClient: DatabaseClient {
  var sessionID: Int { 0 }
  func run(_ sql: String, params: [Any], maxRows: Int, maxCell: Int) throws -> [String: Any] {
    let r = try query(sql, params: params, maxRows: maxRows, maxCell: maxCell)
    return reply(columns: r.columns.map { ["name": $0.name, "table": $0.table, "type": $0.type, "length": 0, "flags": [String]()] },
                 rows: r.rows, truncated: r.truncated, affected: r.affected, insertID: r.insertID.map(String.init))
  }
  func currentDatabase() throws -> String { "main" }
}

extension SQLiteClient: DatabaseClient {
  var sessionID: Int { 0 }
  func run(_ sql: String, params: [Any], maxRows: Int, maxCell: Int) throws -> [String: Any] {
    let r = try query(sql, params: params, maxRows: maxRows, maxCell: maxCell)
    return reply(columns: r.columns.map { ["name": $0.name, "table": $0.table, "type": $0.type, "length": 0, "flags": [String]()] },
                 rows: r.rows, truncated: r.truncated, affected: r.affected, insertID: r.insertID.map(String.init))
  }
  func currentDatabase() throws -> String { "main" }
}

// MARK: - Session (one database connection, on its own queue)

final class DatabaseSession: @unchecked Sendable {
  struct Endpoint: @unchecked Sendable {
    let connection: DatabaseConnection
    let password: String
    let tunnel: DatabaseTunnel?

    var localSocketFallback: String? = nil

    func openTransport() throws -> (stream: MySQLTransport, socketPath: String?) {
      do {
        return (try transport(), nil)
      } catch {
        guard tunnel == nil, connection.kind == "mysql", connection.ssh.isEmpty, connection.port == 3306,
              ["localhost", "127.0.0.1", "::1"].contains(connection.host.lowercased()),
              let path = localSocketFallback else { throw error }
        do {
          return (try SocketTransport(unixPath: path), path)
        } catch let socketError {
          throw DatabaseFailure("\(error.localizedDescription) Socket fallback: \(socketError.localizedDescription)")
        }
      }
    }

    func transport(socketPath: String? = nil, timeout: TimeInterval = 15) throws -> MySQLTransport {
      if let socketPath { return try SocketTransport(unixPath: socketPath) }
      if let tunnel { return try tunnel.openStream(host: connection.host, port: connection.port) }
      return try SocketTransport(host: connection.host, port: connection.port, timeout: timeout)
    }

    /// Signs in and prepares the session (read-only mode). Blocks.
    func makeClient(database: String) throws -> (client: DatabaseClient, socketPath: String?) {
      let c = connection
      switch c.kind {
      case "sqlite":
        guard let tunnel else { return (try SQLiteClient(path: c.database, readOnly: c.readOnly), nil) }
        let shell = try tunnel.openCommand(RemoteSQLiteClient.command(path: c.database, readOnly: c.readOnly))
        return (try RemoteSQLiteClient(transport: shell, path: c.database, host: c.ssh, runOnHost: { [weak tunnel] command in
          // Waits up to 10 s for the command to finish.
          guard let run = try? tunnel?.openCommand(command) else { return }
          let timer = DispatchWorkItem { run.close() }
          DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: timer)
          var buffer = [UInt8](repeating: 0, count: 512)
          while let n = try? buffer.withUnsafeMutableBytes({ try run.read($0) }), n > 0 {}
          timer.cancel()
          run.close()
        }), nil)
      case "postgres":
        func signIn(_ name: String) throws -> PostgresClient {
          try PostgresClient(transport: transport(),
                             options: PostgresConnectOptions(host: c.host, user: c.user, password: password, database: name, ssl: c.ssl))
        }
        let client: PostgresClient
        do { client = try signIn(database) }
        catch let error as PostgresError where database.isEmpty && error.code == "3D000" {
          client = try signIn("postgres")   // no database named after the user: use the default one
        }
        if c.readOnly { _ = try client.query("SET SESSION CHARACTERISTICS AS TRANSACTION READ ONLY") }
        return (client, nil)
      default:
        let (stream, socketPath) = try openTransport()
        let client = try MySQLClient(transport: stream,
                                     options: MySQLConnectOptions(host: c.host, user: c.user, password: password, database: database, ssl: c.ssl,
                                                                 localSocket: socketPath != nil))
        if c.readOnly { _ = try client.query("SET SESSION TRANSACTION READ ONLY") }
        return (client, socketPath)
      }
    }
  }

  struct Info { let version: String; let thread: Int; let database: String }

  private let queue = DispatchQueue(label: "database.session")
  private let lock = NSLock()
  private var client: DatabaseClient?
  private var endpoint: (connection: Endpoint, socketPath: String?)?
  private var running = false

  var isConnected: Bool { lock.withLock { client != nil } }
  var isRunning: Bool { lock.withLock { running } }

  func closeClient() {
    let old = lock.withLock { () -> DatabaseClient? in defer { client = nil }; return client }
    old?.close()
  }

  private func onQueue<T>(_ work: @escaping () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
      queue.async { continuation.resume(with: Result { try work() }) }
    }
  }

  func connect(_ endpoint: Endpoint, database: String) async throws -> Info {
    try await onQueue { [self] in
      closeClient()
      let (client, socketPath) = try endpoint.makeClient(database: database)
      let current = try client.currentDatabase()
      lock.withLock { self.client = client; self.endpoint = (endpoint, socketPath) }
      return Info(version: client.serverVersion, thread: client.sessionID, database: current)
    }
  }

  /// Runs `work` on the session queue. A dropped connection is forgotten so
  /// the next call reconnects.
  func perform(_ work: @escaping () throws -> [String: Any]) async throws -> [String: Any] {
    try await onQueue { [self] in
      lock.withLock { running = true }
      defer { lock.withLock { running = false } }
      do { return try work() }
      catch let error as RemoteShellEnded {
        closeClient()
        throw DatabaseFailure(error.message + " The next query reconnects.")
      }
      catch let error as MySQLError {
        switch error {
        case .closed, .io:
          closeClient()
          throw DatabaseFailure("The query was stopped or the connection dropped. The next query reconnects.")
        default: throw error
        }
      }
    }
  }

  private func current() throws -> DatabaseClient {
    guard let client = lock.withLock({ client }) else { throw MySQLError.closed }
    return client
  }

  private static func pattern(_ p: String) -> NSRegularExpression {
    try! NSRegularExpression(pattern: p, options: [.caseInsensitive, .dotMatchesLineSeparators])
  }

  private static let liftReadOnly = pattern(#"^\s*(/\*.*?\*/\s*)*SET\b[^;]*\b(TRANSACTION|transaction_read_only|tx_read_only)\b"#)
  /// PostgreSQL runs every statement in a simple query, and functions can
  /// change settings, so refuse anything that mentions how to lift read-only.
  private static let liftReadOnlyPostgres = pattern(#"read_only|\b(read\s+write|characteristics|set_config|reset|discard)\b"#)
  private static let useStatement = pattern(#"^\s*use\s+("(?:[^"]|"")+"|`(?:[^`]|``)+`|[^\s;"`]+)\s*;?\s*$"#)

  private func guardReadOnly(_ sql: String, _ readOnly: Bool, kind: String) throws {
    guard readOnly else { return }
    let rule = kind == "postgres" ? Self.liftReadOnlyPostgres : kind == "mysql" ? Self.liftReadOnly : nil
    if let rule, rule.firstMatch(in: sql, range: NSRange(sql.startIndex..., in: sql)) != nil {
      throw DatabaseFailure("This connection is read-only.")
    }
  }

  func query(_ sql: String, params: [Any], maxRows: Int, maxCell: Int, readOnly: Bool) throws -> [String: Any] {
    let client = try current()
    let kind = lock.withLock { endpoint?.connection.connection.kind } ?? "mysql"
    let started = Date()
    if kind != "mysql", let match = Self.useStatement.firstMatch(in: sql, range: NSRange(sql.startIndex..., in: sql)),
       let range = Range(match.range(at: 1), in: sql) {
      // PostgreSQL selects a database when signing in, so USE opens a new session.
      guard kind == "postgres", let endpoint = lock.withLock({ endpoint }) else {
        throw DatabaseFailure("A SQLite connection has one database, main.")
      }
      var name = String(sql[range])
      if let q = name.first, q == "\"" || q == "`" { name = String(name.dropFirst().dropLast()).replacingOccurrences(of: String(q) + String(q), with: String(q)) }
      let (next, _) = try endpoint.connection.makeClient(database: name)
      let selected = try next.currentDatabase()
      lock.withLock { self.client = next }
      client.close()
      return ["columns": [Any](), "rows": [Any](), "truncated": false, "affected": 0, "insertId": NSNull(),
              "elapsed": Date().timeIntervalSince(started) * 1000, "_database": selected]
    }
    try guardReadOnly(sql, readOnly, kind: kind)
    var reply = try client.run(sql, params: params, maxRows: maxRows, maxCell: maxCell)
    reply["elapsed"] = Date().timeIntervalSince(started) * 1000
    if kind == "mysql", sql.range(of: #"^\s*use\s"#, options: [.regularExpression, .caseInsensitive]) != nil {
      reply["_database"] = (try? client.currentDatabase()) ?? ""
    }
    return reply
  }

  /// All statements in one transaction, or none.
  func execute(_ statements: [(sql: String, params: [Any])], readOnly: Bool) throws -> [String: Any] {
    let client = try current()
    let kind = lock.withLock { endpoint?.connection.connection.kind } ?? "mysql"
    if statements.isEmpty { return ["affected": [Int]()] }
    _ = try client.run(kind == "mysql" ? "START TRANSACTION" : "BEGIN")
    var affected: [Int] = []
    var insertID: Any = NSNull()
    for (index, statement) in statements.enumerated() {
      do {
        try guardReadOnly(statement.sql, readOnly, kind: kind)
        let result = try client.run(statement.sql, params: statement.params, maxRows: 0, maxCell: 256)
        affected.append(result["affected"] as? Int ?? 0)
        if let id = result["insertId"] as? String { insertID = id }
      } catch {
        _ = try? client.run("ROLLBACK")
        if case MySQLError.closed = error { throw error }
        if case MySQLError.io = error { throw error }
        throw DatabaseFailure("Statement \(index + 1): \(error.localizedDescription)")
      }
    }
    _ = try client.run("COMMIT")
    return ["affected": affected, "insertId": insertID]
  }

  /// Stops the running statement: MySQL's KILL QUERY or PostgreSQL's cancel
  /// request from a second connection, SQLite's interrupt. Called while the
  /// queue is busy.
  func killRunningQuery() async -> Bool {
    guard let (endpoint, socketPath, client) = lock.withLock({ () -> (Endpoint, String?, DatabaseClient)? in
      guard let endpoint, let client else { return nil }
      return (endpoint.connection, endpoint.socketPath, client)
    }) else { return false }
    if let sqlite = client as? SQLiteClient { sqlite.interrupt(); return true }
    if client is RemoteSQLiteClient { return false }   // ending the shell is the only way; cancel() drops the session
    let postgres = (client as? PostgresClient).map { (processID: $0.processID, secretKey: $0.secretKey) }
    let thread = client.sessionID
    return await withCheckedContinuation { continuation in
      DispatchQueue.global().async {
        var stream: MySQLTransport?
        let timer = DispatchWorkItem { stream?.close() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 6, execute: timer)
        defer { timer.cancel() }
        do {
          stream = try endpoint.transport(socketPath: socketPath, timeout: 5)
          if let postgres {
            try PostgresClient.cancel(over: stream!, processID: postgres.processID, secretKey: postgres.secretKey)
          } else {
            let c = endpoint.connection
            let killer = try MySQLClient(transport: stream!,
                                         options: MySQLConnectOptions(host: c.host, user: c.user, password: endpoint.password, database: "", ssl: c.ssl,
                                                                     localSocket: socketPath != nil))
            _ = try killer.query("KILL QUERY \(thread)")
            killer.quit()
          }
          continuation.resume(returning: true)
        } catch {
          stream?.close()
          continuation.resume(returning: false)
        }
      }
    }
  }
}

// MARK: - Keychain

struct DatabaseKeychain {
  let service: String

  private func query(_ account: String) -> [String: Any] {
    [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
  }

  func get(_ account: String) -> String? {
    var q = query(account)
    q[kSecReturnData as String] = true
    q[kSecMatchLimit as String] = kSecMatchLimitOne
    var item: CFTypeRef?
    guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
    return String(data: data, encoding: .utf8)
  }

  func has(_ account: String) -> Bool {
    var q = query(account)
    q[kSecReturnAttributes as String] = true
    return SecItemCopyMatching(q as CFDictionary, nil) == errSecSuccess
  }

  func set(_ value: String, for account: String) throws {
    let data = Data(value.utf8)
    var status = SecItemUpdate(query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
    if status == errSecItemNotFound {
      var add = query(account)
      add[kSecValueData as String] = data
      add[kSecAttrLabel as String] = service
      add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
      status = SecItemAdd(add as CFDictionary, nil)
    }
    guard status == errSecSuccess else { throw DatabaseFailure("Couldn't save the password in the Keychain (\(status)).") }
  }

  func delete(_ account: String) { SecItemDelete(query(account) as CFDictionary) }
}
