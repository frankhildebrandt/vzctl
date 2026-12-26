import Darwin
import Foundation
import SQLite3
import Testing
import VzDaemonKit
@testable import VzSupervisor

// MARK: - HTTP parser (F69)

struct RestHTTPParserTests {
    private func parse(_ text: String, maxBody: Int = RestHTTP.maxBodyBytes) -> RestHTTP.ParseResult {
        RestHTTP.parse(Data(text.utf8), maxBodyBytes: maxBody)
    }

    private func status(_ result: RestHTTP.ParseResult) -> Int? {
        if case let .invalid(status, _) = result { return status }
        return nil
    }

    @Test func negativeContentLengthIsRejectedInsteadOfTrapping() {
        let result = parse("POST /v1/x HTTP/1.1\r\nHost: localhost\r\nContent-Length: -1\r\n\r\nabc")
        #expect(status(result) == 400)
    }

    @Test func malformedContentLengthsAreRejected() {
        for value in ["abc", "+5", "1 2", "0x10", "", "99999999999999999999999", "٣"] {
            let result = parse("POST /v1/x HTTP/1.1\r\nContent-Length: \(value)\r\n\r\n")
            #expect(status(result) == 400, "Content-Length: \(value)")
        }
        let conflicting = parse("POST /v1/x HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\nab")
        #expect(status(conflicting) == 400)
    }

    @Test func oversizedBodyAndHeadAreRejected() {
        #expect(status(parse("PUT /v1/x HTTP/1.1\r\nContent-Length: 11\r\n\r\n", maxBody: 10)) == 413)
        let huge = "GET /v1/x HTTP/1.1\r\nX: " + String(repeating: "a", count: RestHTTP.maxHeaderBytes + 10)
        #expect(status(parse(huge)) == 431)
        #expect(status(parse(huge + "\r\n\r\n")) == 431)
    }

    @Test func chunkedTransferEncodingIsRefused() {
        let result = parse("POST /v1/x HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n")
        #expect(status(result) == 501)
    }

    @Test func malformedRequestLinesAreRejected() {
        for line in ["GET\r\n\r\n", "GET /x\r\n\r\n", "GET x HTTP/1.1\r\n\r\n", "G@T /x HTTP/1.1\r\n\r\n",
                     "GET /x FTP/1.0\r\n\r\n", "GET /x HTTP/1.1\r\nbroken header\r\n\r\n"] {
            #expect(status(parse(line)) == 400, "\(line.debugDescription)")
        }
        let notUTF8 = Data([0x47, 0x45, 0x54, 0x20, 0xFF, 0xFE, 0x0D, 0x0A, 0x0D, 0x0A])
        if case .invalid = RestHTTP.parse(notUTF8) {} else { Issue.record("non-UTF-8 head must be invalid") }
    }

    @Test func incrementalReaderHandlesSplitTerminatorAndBody() {
        var reader = RestHTTPRequestReader()
        let raw = Array("POST /v1/stacks HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\nhello".utf8)
        var result = RestHTTP.ParseResult.incomplete
        for byte in raw {
            if case .complete = result { Issue.record("completed early") }
            reader.append(Data([byte]))
            result = reader.next()
        }
        guard case let .complete(request) = result else {
            Issue.record("expected a complete request, got \(result)")
            return
        }
        #expect(request.method == "POST")
        #expect(request.body == Data("hello".utf8))
        #expect(request.headers["host"] == "localhost")
    }

    @Test func extraBytesBeyondContentLengthAreNotPartOfBody() {
        guard case let .complete(request) = parse("PUT /v1/x HTTP/1.1\r\nContent-Length: 2\r\n\r\nokEXTRA") else {
            Issue.record("expected complete")
            return
        }
        #expect(request.body == Data("ok".utf8))
    }

    private func target(_ target: String) -> RestHTTPRequest? {
        guard case let .complete(request) = parse("GET \(target) HTTP/1.1\r\n\r\n") else { return nil }
        return request
    }

    @Test func queryPairsWithoutKeyOrValueAreParsedInsteadOfTrapping() {
        #expect(target("/v1/x?=")?.query == ["": ""])
        #expect(target("/v1/x?=a&b&c=&d=1=2")?.query == ["": "a", "b": "", "c": "", "d": "1=2"])
    }

    @Test func percentEncodingIsDecodedAsUTF8AndPlusOnlyInQueries() {
        #expect(target("/v1/x?q=%C3%BCber+uns%2B")?.query == ["q": "über uns+"])
        #expect(RestHTTP.pathSegments("/v1/stacks/caf%C3%A9+bar/demo%2Fweb/100%")
            == ["v1", "stacks", "café+bar", "demo/web", "100%"])
    }

    @Test func randomGarbageNeverCrashesTheParser() {
        var generator = SystemRandomNumberGenerator()
        let alphabet = Array("GETPOST /v1:-\r\n0123456789abcContent-Length".utf8) + [0x00, 0xFF]
        for _ in 0..<2_000 {
            let length = Int.random(in: 0..<200, using: &generator)
            let bytes = (0..<length).map { _ in alphabet.randomElement(using: &generator)! }
            var data = Data(bytes)
            if Bool.random(using: &generator) {
                data = Data("POST /v1/x HTTP/1.1\r\nContent-Length: ".utf8) + data + Data("\r\n\r\n".utf8)
            }
            _ = RestHTTP.parse(data)
            var reader = RestHTTPRequestReader()
            for chunk in stride(from: 0, to: data.count, by: 7) {
                reader.append(data[chunk..<min(chunk + 7, data.count)])
                _ = reader.next()
            }
        }
    }
}

// MARK: - REST server end-to-end over UDS (F69/F73)

@Suite(.serialized)
struct RestServerRobustnessTests {
    private func makeServer() throws -> (RestServer, String, URL) {
        let dir = URL(fileURLWithPath: "/tmp/vzr-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let database = try StateDatabase(path: dir.appendingPathComponent("state.sqlite").path)
        let router = RestRouter(jobs: RestJobRunner(stateDirectory: dir), database: database, stateDirectory: dir)
        let path = dir.appendingPathComponent("api.sock").path
        var limits = RestServer.Limits()
        limits.readTimeout = 0.5
        let server = try RestServer(listenSpec: .unix(path: path), router: router, limits: limits)
        try server.start()
        return (server, path, dir)
    }

    private func roundTrip(_ path: String, _ raw: String) throws -> String {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        defer { Darwin.close(fd) }
        var address = try #require(SocketIO.unixAddress(path: path))
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(connected == 0)
        SocketIO.setNoSigPipe(fd)
        SocketIO.setReceiveTimeout(fd, seconds: 5)
        _ = SocketIO.writeAll(Data(raw.utf8), to: fd)
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count <= 0 { break }
            response.append(buffer, count: count)
        }
        return String(decoding: response, as: UTF8.self)
    }

    @Test func restListenerRejectsRivalsAndPreservesAReplacementOnStop() throws {
        let (server, path, dir) = try makeServer()
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let database = try StateDatabase(path: dir.appendingPathComponent("rival.sqlite").path)
        let router = RestRouter(jobs: RestJobRunner(stateDirectory: dir), database: database, stateDirectory: dir)
        let rival = try RestServer(listenSpec: .unix(path: path), router: router)
        defer { rival.stop() }
        #expect(throws: SupervisorError.self) { try rival.start() }
        try #require(Darwin.unlink(path) == 0)
        try rival.start()
        server.stop()
        let response = try roundTrip(path, "GET /v1/nope HTTP/1.1\r\nHost: local\r\n\r\n")
        #expect(response.hasPrefix("HTTP/1.1 404 "))
    }

    @Test func negativeContentLengthGets400AndServerKeepsServing() throws {
        let (server, path, dir) = try makeServer()
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let bad = try roundTrip(path, "POST /v1/stacks HTTP/1.1\r\nHost: localhost\r\nContent-Length: -1\r\n\r\n{}")
        #expect(bad.hasPrefix("HTTP/1.1 400 "))
        #expect(bad.contains("\"bad_request\""))
        let ok = try roundTrip(path, "GET /v1/nope HTTP/1.1\r\nHost: localhost\r\n\r\n")
        #expect(ok.hasPrefix("HTTP/1.1 404 "))
    }

    @Test func projectSecretRoutesUsePrivateProjectSlotsAndAcceptTauriPlainText() throws {
        let (server, path, state) = try makeServer()
        defer { server.stop(); try? FileManager.default.removeItem(at: state) }
        let route = "/v1/projects/demo/oidc/secret"
        func send(_ method: String, _ url: String, _ body: String = "", mime: String = "application/json") throws -> String {
            try roundTrip(path, "\(method) \(url) HTTP/1.1\r\nHost: local\r\nContent-Type: \(mime)\r\nContent-Length: \(body.utf8.count)\r\n\r\n" + body)
        }
        let capabilities = try send("GET", route + "/capabilities")
        #expect(capabilities.contains(#""staging":1"#))
        #expect(!FileManager.default.fileExists(atPath: state.appending(path: "projects").path))

        let legacy = #"{"content":"literal Tauri secret"}"# + "\n"
        let response = try send("PUT", route, legacy, mime: "text/plain; charset=utf-8")
        #expect(response.hasPrefix("HTTP/1.1 200 "))
        #expect(!response.contains("literal Tauri secret"))
        let dir = try ScopedDirectory.projectSecrets(state: state, project: "demo", create: false)
        #expect(try dir.read("uplink-secret") == legacy)
        var info = stat()
        #expect(fstatat(dir.fd, "uplink-secret", &info, AT_SYMLINK_NOFOLLOW) == 0 && info.st_mode & 0o777 == 0o600)
        let busy = try dir.withLock(".uplink-secret.lock") {
            try send("PUT", route, "racing", mime: "text/plain")
        }
        #expect(busy.hasPrefix("HTTP/1.1 409 "))

        let upload = ProjectSecretUpload(slot: UUID(), content: "upload fixture")
        let body = String(decoding: try JSONEncoder().encode(upload), as: UTF8.self)
        do {
            let slot = try dir.stage("", as: "uplink-secret", uploadSlot: upload.slot)
            defer { withExtendedLifetime(slot) {} }
            #expect(try send("POST", "/v1/projects/other/oidc/secret", body).hasPrefix("HTTP/1.1 400 "))
            #expect(fstatat(dir.fd, slot.temp, &info, AT_SYMLINK_NOFOLLOW) == 0 && info.st_size == 0 && info.st_mode & 0o777 == 0o600)
            let accepted = try send("POST", route, body)
            #expect(accepted.hasPrefix("HTTP/1.1 200 ") && !accepted.contains(upload.content))
            #expect(try dir.read(slot.temp) == upload.content)
            #expect(try send("POST", route, body).hasPrefix("HTTP/1.1 400 "))
            #expect(try dir.read("uplink-secret") == legacy)
        }
        let links = state.appending(path: "projects/demo/oidc").appending(path: ProjectSecretUpload.filename(upload.slot))
        let outside = state.appending(path: "outside")
        try Data().write(to: outside)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: outside.path)
        try FileManager.default.createSymbolicLink(at: links, withDestinationURL: outside)
        #expect(try send("POST", route, body).hasPrefix("HTTP/1.1 400 "))
        try FileManager.default.removeItem(at: links)
        try FileManager.default.linkItem(at: outside, to: links)
        #expect(try send("POST", route, body).hasPrefix("HTTP/1.1 400 "))
        #expect(try Data(contentsOf: outside).isEmpty)
        #expect(try send("GET", route).hasPrefix("HTTP/1.1 404 "))
    }

    @Test func slowClientIsCutOffByReadTimeout() throws {
        let (server, path, dir) = try makeServer()
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        let started = Date()
        let response = try roundTrip(path, "GET /v1/nope HTTP/1.1\r\nHost: local")
        #expect(response.isEmpty)
        #expect(Date().timeIntervalSince(started) < 4)
    }
}

// MARK: - TCP auth (F80)

struct RestTCPAuthTests {
    private func request(_ headers: [String: String]) -> RestHTTPRequest {
        RestHTTPRequest(method: "GET", path: "/v1/vms", query: [:], headers: headers, body: Data())
    }

    @Test func tokenFileIsCreatedWith0600AndReused() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vzauth-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = RestTCPAuth.defaultTokenURL(stateDirectory: dir)
        let first = try RestTCPAuth.load(tokenURL: url, port: 8080)
        var info = stat()
        #expect(stat(url.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)
        #expect(first.token.count == 64)
        let second = try RestTCPAuth.load(tokenURL: url, port: 8080)
        #expect(second.token == first.token)
        // A world-readable token is considered leaked and replaced.
        _ = chmod(url.path, 0o644)
        let third = try RestTCPAuth.load(tokenURL: url, port: 8080)
        #expect(third.token != first.token)
        #expect(stat(url.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)
    }

    @Test func requestsNeedBearerLoopbackHostAndNoOrigin() {
        let auth = RestTCPAuth(token: String(repeating: "a", count: 64), tokenPath: "/x", port: 8080)
        let bearer = "Bearer " + String(repeating: "a", count: 64)
        #expect(auth.check(request(["host": "127.0.0.1:8080", "authorization": bearer])) == nil)
        #expect(auth.check(request(["host": "localhost", "authorization": bearer])) == nil)
        #expect(auth.check(request(["host": "[::1]:8080", "authorization": bearer])) == nil)
        #expect(auth.check(request(["host": "127.0.0.1:8080"]))?.status == 401)
        #expect(auth.check(request(["host": "127.0.0.1:8080", "authorization": "Bearer nope"]))?.status == 401)
        #expect(auth.check(request(["host": "127.0.0.1:8080", "authorization": "Basic Zm9v"]))?.status == 401)
        #expect(auth.check(request(["authorization": bearer]))?.status == 403)
        #expect(auth.check(request(["host": "evil.example:8080", "authorization": bearer]))?.status == 403)
        #expect(auth.check(request(["host": "127.0.0.1:9999", "authorization": bearer]))?.status == 403)
        #expect(auth.check(request([
            "host": "127.0.0.1:8080", "authorization": bearer, "origin": "http://evil.example",
        ]))?.status == 403)
    }

    @Test func constantTimeCompareMatchesEquality() {
        #expect(RestTCPAuth.constantTimeEqual("abc", "abc"))
        #expect(!RestTCPAuth.constantTimeEqual("abc", "abd"))
        #expect(!RestTCPAuth.constantTimeEqual("abc", "abcd"))
        #expect(!RestTCPAuth.constantTimeEqual("", "a"))
    }
}

// MARK: - Uplink secret project validation (F81)

struct RestProjectNameTests {
    @Test func traversalAndSeparatorsAreRejected() throws {
        for bad in ["..", ".", "../etc", "a/b", "a\\b", "", "a..b", "-x", ".hidden", "a b", "ä",
                    String(repeating: "a", count: 64), "a\u{0}b"] {
            #expect(!RestRouter.isSafeProjectName(bad), "\(bad.debugDescription)")
        }
        for good in ["edge-dmz", "iq_store", "shop.v2", "a", "k3s"] {
            #expect(RestRouter.isSafeProjectName(good), "\(good)")
        }
    }

    @Test func secretEndpointRefusesEncodedTraversal() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vzsecret-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let database = try StateDatabase(path: dir.appendingPathComponent("state.sqlite").path)
        let router = RestRouter(jobs: RestJobRunner(stateDirectory: dir), database: database, stateDirectory: dir)
        let response = router.handle(RestHTTPRequest(
            method: "PUT", path: "/v1/projects/..%2F..%2Fescape/oidc/secret",
            query: [:], headers: [:], body: Data("s3cret".utf8)
        ))
        #expect(response.status == 400)
        let escaped = dir.deletingLastPathComponent().appendingPathComponent("escape")
        #expect(!FileManager.default.fileExists(atPath: escaped.path))

        let ok = router.handle(RestHTTPRequest(
            method: "PUT", path: "/v1/projects/demo/oidc/secret",
            query: [:], headers: [:], body: Data("s3cret".utf8)
        ))
        #expect(ok.status == 200)
        let secret = dir.appendingPathComponent("projects/demo/oidc/uplink-secret")
        #expect(try String(contentsOf: secret, encoding: .utf8) == "s3cret")
    }
}

// MARK: - SQLite serialization + migrations (F71/F72/F77)

private func tempDatabasePath() throws -> (String, URL) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vzdb-\(UUID())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return (dir.appendingPathComponent("state.sqlite").path, dir)
}

private func rawSQL(_ path: String, _ sql: String) throws {
    var db: OpaquePointer?
    guard sqlite3_open(path, &db) == SQLITE_OK else { throw NSError(domain: "SQLite", code: 1) }
    defer { sqlite3_close(db) }
    var error: UnsafeMutablePointer<CChar>?
    guard sqlite3_exec(db, sql, nil, nil, &error) == SQLITE_OK else {
        let message = error.map { String(cString: $0) } ?? "SQLite error"
        sqlite3_free(error)
        throw NSError(domain: message, code: 2)
    }
}

struct StateDatabaseRobustnessTests {
    @Test func freshDatabaseIsStampedWithCurrentSchemaVersion() throws {
        let (path, dir) = try tempDatabasePath()
        defer { try? FileManager.default.removeItem(at: dir) }
        let database = try StateDatabase(path: path)
        #expect(try database.userVersion() == StateDatabase.schemaVersion)
        // Reopen is a no-op.
        let reopened = try StateDatabase(path: path)
        #expect(try reopened.userVersion() == StateDatabase.schemaVersion)
    }

    @Test func unversionedLegacyDatabaseGainsMissingColumns() throws {
        let (path, dir) = try tempDatabasePath()
        defer { try? FileManager.default.removeItem(at: dir) }
        try rawSQL(path, """
        CREATE TABLE networks (
          name TEXT PRIMARY KEY, cidr TEXT NOT NULL UNIQUE, mode TEXT NOT NULL,
          labels_json TEXT NOT NULL DEFAULT '{}', project TEXT, stack TEXT,
          runtime_state TEXT NOT NULL DEFAULT 'pending', last_error TEXT, updated_at TEXT NOT NULL
        );
        CREATE TABLE edge_projects (
          project TEXT PRIMARY KEY, host_services_json TEXT NOT NULL DEFAULT '[]',
          ingress_json TEXT, oidc_json TEXT, updated_at TEXT NOT NULL
        );
        INSERT INTO networks(name, cidr, mode, updated_at) VALUES ('lan', '10.70.0.0/24', 'shared', 'x');
        """)
        let database = try StateDatabase(path: path)
        #expect(try database.userVersion() == StateDatabase.schemaVersion)
        let columns = try database.columns(of: "networks")
        for column in ["nat_egress", "backend", "logical_name"] { #expect(columns.contains(column)) }
        #expect(try database.columns(of: "edge_projects").contains("dns_records_json"))
        let network = try #require(try database.networks().first)
        #expect(network.natEgress)
        #expect(network.backend == "vmnet")
        #expect(network.name == "lan")
    }

    @Test func newerSchemaIsRefused() throws {
        let (path, dir) = try tempDatabasePath()
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try StateDatabase(path: path)
        try rawSQL(path, "PRAGMA user_version = 99;")
        #expect(throws: (any Error).self) { _ = try StateDatabase(path: path) }
    }

    @Test func failedMigrationKeepsPreviousVersion() throws {
        let (path, dir) = try tempDatabasePath()
        defer { try? FileManager.default.removeItem(at: dir) }
        try rawSQL(path, """
        CREATE TABLE networks (
          name TEXT PRIMARY KEY, cidr TEXT NOT NULL UNIQUE, mode TEXT NOT NULL,
          labels_json TEXT NOT NULL DEFAULT '{}', project TEXT, stack TEXT,
          runtime_state TEXT NOT NULL DEFAULT 'pending', last_error TEXT, updated_at TEXT NOT NULL,
          logical_name TEXT
        );
        INSERT INTO networks(name,cidr,mode,project,logical_name,updated_at) VALUES
          ('a','10.10.0.0/24','shared','demo','lan','x'), ('b','10.11.0.0/24','shared','demo','lan','x');
        """)
        #expect(throws: (any Error).self) { _ = try StateDatabase(path: path) }
        var db: OpaquePointer?
        #expect(sqlite3_open(path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        #expect(sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &statement, nil) == SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        #expect(sqlite3_step(statement) == SQLITE_ROW)
        #expect(sqlite3_column_int(statement, 0) == 1, "v1 committed, v2 rolled back")
    }

    @Test func concurrentTransactionsNeverInterleave() throws {
        let (path, dir) = try tempDatabasePath()
        defer { try? FileManager.default.removeItem(at: dir) }
        let database = try StateDatabase(path: path)
        let errors = ErrorBox()
        DispatchQueue.concurrentPerform(iterations: 16) { worker in
            for round in 0..<20 {
                let records = (0..<5).map { index in
                    PortForwardRecord(
                        bind: "127.0.0.1", hostPort: UInt16(20_000 + worker * 100 + index),
                        guestIP: "10.0.0.\(worker + 10)", guestPort: 80, vmID: "p/vm\(worker)",
                        source: "test", project: "p", stack: "s\(worker)", state: "active",
                        updatedAt: "r\(round)"
                    )
                }
                do {
                    try database.replacePortForwards(project: "p", stack: "s\(worker)", records: records)
                    let mine = try database.portForwards(project: "p", stack: "s\(worker)")
                    if mine.count != 5 { errors.add("worker \(worker) saw \(mine.count) rows") }
                    _ = try database.nextEdgeGeneration()
                } catch {
                    errors.add(String(describing: error))
                }
            }
        }
        #expect(errors.values.isEmpty, "\(errors.values.prefix(3))")
        #expect(try database.portForwards(project: "p").count == 16 * 5)
        #expect(try database.nextEdgeGeneration() == 16 * 20 + 1)
    }

    @Test func constraintViolationsAreTypedAndTransactionsRollBack() throws {
        let (path, dir) = try tempDatabasePath()
        defer { try? FileManager.default.removeItem(at: dir) }
        let database = try StateDatabase(path: path)
        let record = PortForwardRecord(
            bind: "127.0.0.1", hostPort: 18_080, guestIP: "10.0.0.10", guestPort: 80,
            vmID: "p/a", source: "test", project: "p", stack: "s", state: "active", updatedAt: "x"
        )
        do {
            // Duplicate primary key inside one transaction: nothing may be left behind.
            try database.replacePortForwards(project: "p", stack: "s", records: [record, record])
            Issue.record("duplicate key must fail")
        } catch SupervisorError.databaseConstraint {
        } catch {
            Issue.record("expected databaseConstraint, got \(error)")
        }
        #expect(try database.portForwards(project: "p").isEmpty)
    }
}

private final class ErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    var values: [String] { lock.withLock { items } }
    func add(_ value: String) { lock.withLock { items.append(value) } }
}

// MARK: - Job shutdown (F78)

struct RestJobShutdownTests {
    @Test func shutdownStopsRunningJobProcessesAndRefusesNewJobs() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vzjobs-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("fake-vzctl")
        try "#!/bin/sh\nexec /bin/sleep 30\n".write(to: script, atomically: true, encoding: .utf8)
        _ = chmod(script.path, 0o700)
        let runner = RestJobRunner(stateDirectory: dir, vzctlPath: script.path)
        let id = try runner.start(kind: "apply", arguments: ["apply"])
        let deadline = Date().addingTimeInterval(3)
        while runner.get(id)?.status != .running, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        let started = Date()
        runner.shutdown(timeout: 8)
        #expect(Date().timeIntervalSince(started) < 8)
        #expect(runner.get(id)?.status == .failed)
        #expect(runner.get(id)?.error?.contains("shut down") == true)
        #expect(throws: RestRouteError.self) { _ = try runner.start(kind: "apply", arguments: []) }
    }
}

@Test func restartedHelperReplacesOnlyADeadPredecessor() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try SupervisorServer(stateDirectory: root)
    defer { server.stop() }
    let predecessor = Process()
    predecessor.executableURL = URL(fileURLWithPath: "/bin/sleep")
    predecessor.arguments = ["30"]
    try predecessor.run()
    func hello(pid: Int32) -> JSONValue? {
        server.dispatchRPC(method: "helper.hello", params: .object([
            "vm_id": .string("demo/web"), "state": .string("running"),
            "pid": .number(Double(pid)), "bundle": .string("/tmp/bundle"),
        ])).result
    }
    #expect(hello(pid: predecessor.processIdentifier) == .object(["ok": .bool(true)]))
    #expect(hello(pid: getpid()) == .object(["ok": .bool(false)]))
    predecessor.terminate()
    predecessor.waitUntilExit()
    #expect(hello(pid: getpid()) == .object(["ok": .bool(true)]))
}

/// No edge listens in the temporary state directory, so every reconcile is rejected.
@Test func rejectedEdgeStateIsNotKept() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try SupervisorServer(stateDirectory: root)
    defer { server.stop() }
    let port = server.dispatchRPC(method: "port.ensure", params: .object([
        "project": .string("p"), "stack": .string("s"),
        "ports": .array([.object([
            "bind": .string("127.0.0.1"), "host_port": .number(8080),
            "guest_ip": .string("10.0.0.10"), "guest_port": .number(80), "vm_id": .string("p/web"),
        ])]),
    ]))
    let records = server.dispatchRPC(method: "dns.records.ensure", params: .object([
        "project": .string("p"), "records": .array([.object(["name": .string("web")])]),
    ]))
    let oidc = server.dispatchRPC(method: "oidc.ensure", params: .object([
        "project": .string("p"), "config": .string("issuer: x"),
    ]))
    #expect([port, records, oidc].allSatisfy { $0.error != nil })
    #expect(try server.database.portForwards().isEmpty)
    let project = try server.database.edgeProjects().first { $0.project == "p" }
    #expect(project?.dnsRecords ?? .array([]) == .array([]))
    #expect(project?.oidc == nil)
}
