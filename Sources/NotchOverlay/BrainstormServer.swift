import CryptoKit
import Foundation
import Network

/// Brainstorm: malý server pro stránku s myšlenkovou mapou (složka Brainstorm/ v repu,
/// v appce Contents/Resources/Brainstorm). Poslouchá jen na 127.0.0.1.
///  - statické soubory stránky,
///  - /api/… plocha, historie ploch, klíč a volání OpenAI (BrainstormAI),
///  - /ws živý přepis mikrofonu (BrainstormLive).
/// Plochy leží v ~/Library/Application Support/NotchOverlay/Brainstorm, klíč v Klíčence.
final class BrainstormServer: @unchecked Sendable {
    static let shared = BrainstormServer()

    struct Config {
        /// Pevný port drží stejný origin stránky (localStorage); obsazený → libovolný volný.
        var port: UInt16 = 5187
        var dataDir = BrainstormServer.defaultDataDir
        var webDir = BrainstormServer.bundledWebDir
    }

    static var defaultDataDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NotchOverlay/Brainstorm", isDirectory: true)
    }

    /// Stránka v bundlu appky; holá binárka z repa (bin/NotchOverlay) bere ../Brainstorm.
    static var bundledWebDir: URL? {
        var candidates: [URL] = []
        if let r = Bundle.main.resourceURL { candidates.append(r.appendingPathComponent("Brainstorm", isDirectory: true)) }
        if let exe = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            candidates.append(exe.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Brainstorm", isDirectory: true))
        }
        return candidates.first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("index.html").path) }
    }

    var config = Config()
    /// Klíč OpenAI. Výchozí je Klíčenka; testovací režim ho drží jen v paměti.
    var readKey: () -> String? = { BrainstormKey.current }
    var saveKey: (String) -> Bool = { BrainstormKey.save($0) }

    let queue = DispatchQueue(label: "notch.brainstorm.server")
    private var listener: NWListener?
    private var port: UInt16?
    private var waiting: [(UInt16?) -> Void] = []
    private var connections: [ObjectIdentifier: BrainstormConnection] = [:]

    private var boardURL: URL { config.dataDir.appendingPathComponent("board.json") }
    private var archiveDir: URL { config.dataDir.appendingPathComponent("archive", isDirectory: true) }

    // MARK: - Start

    /// Spustí server (jednou) a zavolá `done` na hlavním vlákně s portem, nebo nil.
    func start(_ done: @escaping (UInt16?) -> Void) {
        queue.async { [self] in
            if let port {
                DispatchQueue.main.async { done(port) }
                return
            }
            waiting.append(done)
            guard waiting.count == 1 else { return }
            try? FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
            listen(on: config.port, fallback: true)
        }
    }

    private func finishStart(_ p: UInt16?) {
        port = p
        let callbacks = waiting
        waiting = []
        DispatchQueue.main.async { callbacks.forEach { $0(p) } }
    }

    private func listen(on p: UInt16, fallback: Bool) {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: p) ?? .any)
        guard let l = try? NWListener(using: params) else {
            if fallback { listen(on: 0, fallback: false) } else { finishStart(nil) }
            return
        }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.listener = l
                BrainstormLog.log("server běží na http://127.0.0.1:\(l.port?.rawValue ?? 0)")
                self.finishStart(l.port?.rawValue)
            case .failed(let e), .waiting(let e):
                l.cancel()
                guard self.port == nil, self.listener == nil else { return }
                BrainstormLog.log("port \(p) nejde (\(e)), \(fallback ? "zkouším jiný" : "server nepoběží")")
                if fallback { self.listen(on: 0, fallback: false) } else { self.finishStart(nil) }
            default:
                break
            }
        }
        l.start(queue: queue)
    }

    private func accept(_ c: NWConnection) {
        let conn = BrainstormConnection(c, server: self)
        connections[ObjectIdentifier(conn)] = conn
        conn.start()
    }

    func connectionEnded(_ conn: BrainstormConnection) {
        connections[ObjectIdentifier(conn)] = nil
    }

    // MARK: - Ochrana

    /// Klíč je jen na tomhle Macu: cizí web nesmí volat API ani otevřít WebSocket
    /// (Origin), ani se sem dostat přes podvržené DNS (Host).
    func allowed(_ r: BrainstormRequest) -> Bool {
        guard let port else { return false }
        let hosts = ["127.0.0.1:\(port)", "localhost:\(port)"]
        guard let host = r.headers["host"], hosts.contains(host.lowercased()) else { return false }
        if let origin = r.headers["origin"] { return hosts.contains { "http://\($0)" == origin.lowercased() } }
        return true
    }

    // MARK: - API

    func handle(_ r: BrainstormRequest) async -> BrainstormResponse {
        do {
            switch (r.method, r.path) {
            case ("GET", "/api/status"):
                return .json(["hasKey": readKey() != nil,
                              "models": ["transcribe": BrainstormAI.transcribeModel,
                                         "map": BrainstormAI.mapModel, "coach": BrainstormAI.coachModel]])
            case ("POST", "/api/key"):
                let key = (r.jsonBody["key"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard BrainstormKey.looksValid(key) else { return .error("This doesn't look like an OpenAI key.", 400) }
                guard saveKey(key) else { return .error("Couldn't save the key to the Keychain.", 500) }
                return .json(["ok": true])
            case ("GET", "/api/board"):
                if let d = try? Data(contentsOf: boardURL) { return BrainstormResponse(body: d, type: "application/json") }
                return .json([:])
            case ("PUT", "/api/board"):
                return try putBoard(r.body)
            case ("POST", "/api/new"):
                try archiveCurrent()
                return .json(["ok": true])
            case ("GET", "/api/archive"):
                return .json(archiveList())
            case ("POST", "/api/open"):
                let name = r.jsonBody["name"] as? String ?? ""
                let file = archiveDir.appendingPathComponent(name)
                guard Self.safeName(name), FileManager.default.fileExists(atPath: file.path) else {
                    return .error("not found", 404)
                }
                try archiveCurrent()   // prázdná plocha zůstane na místě a přesun ji přepíše
                try Self.move(file, to: boardURL)
                return .json(["ok": true])
            case ("POST", "/api/map"), ("POST", "/api/coach"), ("POST", "/api/summary"):
                guard let key = readKey() else { return .error("The OpenAI API key is missing.", 401) }
                let p = r.jsonBody
                let result: Any
                switch r.path {
                case "/api/map": result = try await BrainstormAI.mapPatch(p, key: key)
                case "/api/coach": result = try await BrainstormAI.coach(p, key: key)
                default: result = try await BrainstormAI.summarize(p, key: key)
                }
                return .json(result)
            default:
                break
            }
        } catch let e as BrainstormAI.Failure {
            BrainstormLog.log("[api] \(r.path): \(e.message)")
            return .error(e.message, e.status)
        } catch {
            BrainstormLog.log("[api] \(r.path): \(error)")
            return .error(error.localizedDescription, 500)
        }
        if r.method == "GET" { return staticFile(r.path) }
        return .error("not found", 404)
    }

    private func putBoard(_ body: Data) throws -> BrainstormResponse {
        guard body.count <= 20_000_000 else { return .error("too large", 413) }
        guard let incoming = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            return .error("The board isn't valid JSON.", 400)
        }
        // Starší otevřená stránka nesmí přepsat novou mapu plochou ve starém formátu.
        if incoming["v"] as? Int != 2, let d = try? Data(contentsOf: boardURL),
           ((try? JSONSerialization.jsonObject(with: d)) as? [String: Any])?["v"] as? Int == 2 {
            return .error("This page is out of date. Reload it.", 409)
        }
        try body.write(to: boardURL, options: .atomic)
        return .json(["ok": true])
    }

    /// Aktuální plochu přesune do historie (prázdnou nechá být).
    private func archiveCurrent() throws {
        guard let d = try? Data(contentsOf: boardURL) else { return }
        guard let b = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return }
        let hasContent = ["nodes", "cards", "turns"].contains { !((b[$0] as? [Any]) ?? []).isEmpty }
        guard hasContent else { return }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let stamp = f.string(from: Date()).replacingOccurrences(of: ":", with: "-").replacingOccurrences(of: ".", with: "-")
        try FileManager.default.createDirectory(at: archiveDir, withIntermediateDirectories: true)
        try Self.move(boardURL, to: archiveDir.appendingPathComponent("\(stamp).json"))
    }

    /// Přesun, který existující cíl přepíše (rename(2)); FileManager.moveItem by selhal.
    private static func move(_ from: URL, to: URL) throws {
        guard rename(from.path, to.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno),
                          userInfo: [NSLocalizedDescriptionKey: "Couldn't move the file: \(String(cString: strerror(errno)))"])
        }
    }

    private func archiveList() -> [[String: Any]] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: archiveDir.path)) ?? [])
            .filter(Self.safeName).sorted().reversed()
        var list: [[String: Any]] = []
        for name in names.prefix(60) {
            guard let d = try? Data(contentsOf: archiveDir.appendingPathComponent(name)),
                  let b = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { continue }
            let count = ((b["nodes"] as? [Any]) ?? (b["cards"] as? [Any]) ?? []).count
            list.append(["name": name, "title": b["title"] as? String ?? "", "nodes": count,
                         "savedAt": b["savedAt"] ?? 0])
        }
        return list
    }

    static func safeName(_ n: String) -> Bool {
        !n.contains("..") && n.hasSuffix(".json")
            && n.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "_.-".unicodeScalars.contains($0) }
    }

    private static let mime = [
        "html": "text/html; charset=utf-8", "js": "text/javascript; charset=utf-8",
        "css": "text/css; charset=utf-8", "svg": "image/svg+xml", "json": "application/json", "wav": "audio/wav",
    ]

    private func staticFile(_ path: String) -> BrainstormResponse {
        guard let web = config.webDir?.standardizedFileURL else { return .error("The Brainstorm folder is missing.", 500) }
        let rel = path == "/" ? "index.html" : String((path.removingPercentEncoding ?? path).dropFirst())
        let file = web.appendingPathComponent(rel).standardizedFileURL
        guard file.path.hasPrefix(web.path + "/"), let d = try? Data(contentsOf: file) else {
            return .error("not found", 404)
        }
        return BrainstormResponse(body: d, type: Self.mime[file.pathExtension] ?? "application/octet-stream")
    }
}

// MARK: - HTTP

struct BrainstormRequest {
    var method = ""
    var path = ""
    var headers: [String: String] = [:]
    var body = Data()

    var jsonBody: [String: Any] { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:] }
}

struct BrainstormResponse {
    var status = 200
    var body = Data()
    var type = "application/json"

    init(status: Int = 200, body: Data = Data(), type: String = "application/json") {
        self.status = status
        self.body = body
        self.type = type
    }

    static func json(_ o: Any, _ status: Int = 200) -> BrainstormResponse {
        let d = (try? JSONSerialization.data(withJSONObject: o)) ?? Data("{}".utf8)
        return BrainstormResponse(status: status, body: d)
    }

    static func error(_ message: String, _ status: Int) -> BrainstormResponse {
        .json(["error": message], status)
    }

    func encoded() -> Data {
        let reasons = [200: "OK", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found",
                       409: "Conflict", 413: "Payload Too Large", 500: "Internal Server Error",
                       502: "Bad Gateway", 504: "Gateway Timeout"]
        var head = "HTTP/1.1 \(status) \(reasons[status] ?? "Error")\r\n"
        head += "Content-Type: \(type)\r\nContent-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + body
    }
}

/// Jedno spojení: HTTP požadavek (pak se zavře), nebo po upgradu WebSocket pro /ws.
final class BrainstormConnection: @unchecked Sendable {
    private let c: NWConnection
    private unowned let server: BrainstormServer
    private var buffer = Data()
    private var handled = false
    private var isWebSocket = false
    private var live: BrainstormLive?
    private var fragments: [UInt8] = []
    private var fragmentOp: UInt8 = 0
    private var ended = false

    private static let maxBody = 21_000_000
    private static let maxFrame = 2 << 20

    init(_ c: NWConnection, server: BrainstormServer) {
        self.c = c
        self.server = server
    }

    func start() {
        c.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.end()
            default: break
            }
        }
        c.start(queue: server.queue)
        receive()
    }

    private func receive() {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, complete, error in
            guard let self, !self.ended else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                self.isWebSocket ? self.processFrames() : self.processHTTP()
            }
            if complete || error != nil {
                self.end()
                return
            }
            if !self.ended && (self.isWebSocket || !self.handled) { self.receive() }
        }
    }

    private func end() {
        guard !ended else { return }
        ended = true
        live?.close()
        live = nil
        c.cancel()
        server.connectionEnded(self)
    }

    // MARK: HTTP

    private func processHTTP() {
        guard !handled, let headEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            if buffer.count > 64 << 10, buffer.range(of: Data("\r\n\r\n".utf8)) == nil { end() }
            return
        }
        let head = String(decoding: buffer[..<headEnd.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        guard first.count >= 2 else { end(); return }
        var r = BrainstormRequest()
        r.method = String(first[0]).uppercased()
        let target = String(first[1])
        r.path = String(target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? "/")
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            r.headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(r.headers["content-length"] ?? "0") ?? -1
        guard length >= 0 else { end(); return }   // záporná nebo nečitelná délka
        guard length <= Self.maxBody else {
            handled = true
            respond(.error("too large", 413))
            return
        }
        let bodyStart = headEnd.upperBound
        guard buffer.count - bodyStart >= length else { return }   // tělo ještě nedorazilo
        r.body = buffer.subdata(in: bodyStart..<(bodyStart + length))
        handled = true
        if BrainstormLog.verbose { BrainstormLog.log("\(r.method) \(r.path) \(r.body.count) B") }

        guard server.allowed(r) else {
            respond(BrainstormResponse(status: 403, body: Data("forbidden".utf8), type: "text/plain"))
            return
        }
        if r.path == "/ws" {
            upgrade(r, rest: buffer.subdata(in: (bodyStart + length)..<buffer.count))
            return
        }
        Task { [weak self] in
            guard let self else { return }
            let res = await self.server.handle(r)
            self.server.queue.async { self.respond(res) }
        }
    }

    private func respond(_ res: BrainstormResponse) {
        guard !ended else { return }
        c.send(content: res.encoded(), completion: .contentProcessed { [weak self] _ in
            self?.server.queue.async { self?.end() }
        })
    }

    // MARK: WebSocket

    private func upgrade(_ r: BrainstormRequest, rest: Data) {
        guard r.headers["upgrade"]?.lowercased() == "websocket", let key = r.headers["sec-websocket-key"] else {
            respond(.error("upgrade failed", 400))
            return
        }
        let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)))
            .base64EncodedString()
        let head = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            + "Sec-WebSocket-Accept: \(accept)\r\n\r\n"
        c.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
        isWebSocket = true
        buffer = rest
        let apiKey = server.readKey()
        live = BrainstormLive(queue: server.queue, key: apiKey) { [weak self] text in
            self?.sendFrame(0x1, Data(text.utf8))
        }
        if let apiKey { BrainstormAI.warmUp(key: apiKey) }   // první zakreslení pak nečeká na spojení
        processFrames()
    }

    private func processFrames() {
        while buffer.count >= 2 {
            let bytes = [UInt8](buffer.prefix(14))
            let fin = bytes[0] & 0x80 != 0
            let op = bytes[0] & 0x0F
            let masked = bytes[1] & 0x80 != 0
            var len = Int(bytes[1] & 0x7F)
            var off = 2
            if len == 126 {
                guard bytes.count >= 4 else { return }
                len = Int(bytes[2]) << 8 | Int(bytes[3])
                off = 4
            } else if len == 127 {
                guard bytes.count >= 10 else { return }
                len = bytes[2..<10].reduce(0) { $0 << 8 | Int($1) }
                off = 10
            }
            guard len >= 0, len <= Self.maxFrame else { close(code: 1009); return }   // 64bitová délka s horním bitem je záporná
            let maskOff = off
            if masked { off += 4 }
            guard buffer.count >= off + len else { return }
            var payload = [UInt8](buffer.subdata(in: off..<(off + len)))
            if masked {
                let m = [UInt8](buffer.subdata(in: maskOff..<(maskOff + 4)))
                for i in payload.indices { payload[i] ^= m[i & 3] }
            }
            buffer = buffer.subdata(in: (off + len)..<buffer.count)
            frame(op: op, fin: fin, payload: payload)
            if ended { return }
        }
    }

    private func frame(op: UInt8, fin: Bool, payload: [UInt8]) {
        switch op {
        case 0x8:
            close(code: 1000)
        case 0x9:
            sendFrame(0xA, Data(payload))
        case 0xA:
            break
        case 0x0, 0x1, 0x2:
            if op != 0 { fragmentOp = op; fragments = [] }
            fragments += payload
            guard fin else {
                if fragments.count > Self.maxFrame { close(code: 1009) }
                return
            }
            let message = fragments
            fragments = []
            if fragmentOp == 0x1 {
                if let o = (try? JSONSerialization.jsonObject(with: Data(message))) as? [String: Any] { live?.control(o) }
            } else {
                live?.audio(message)
            }
        default:
            close(code: 1002)
        }
    }

    private func sendFrame(_ op: UInt8, _ payload: Data) {
        server.queue.async { [weak self] in
            guard let self, !self.ended else { return }
            var head: [UInt8] = [0x80 | op]
            let n = payload.count
            if n < 126 {
                head.append(UInt8(n))
            } else if n < 1 << 16 {
                head += [126, UInt8(n >> 8), UInt8(n & 0xFF)]
            } else {
                head.append(127)
                head += (0..<8).reversed().map { UInt8((n >> ($0 * 8)) & 0xFF) }
            }
            self.c.send(content: Data(head) + payload, completion: .contentProcessed { _ in })
        }
    }

    private func close(code: UInt16) {
        guard !ended else { return }
        live?.close()
        live = nil
        let frame = Data([0x88, 2, UInt8(code >> 8), UInt8(code & 0xFF)])
        c.send(content: frame, completion: .contentProcessed { [weak self] _ in
            self?.server.queue.async { self?.end() }
        })
    }
}

/// Klíč OpenAI pro Brainstorm: v Klíčence (stejně jako loginy účtů), v paměti jen kopie.
enum BrainstormKey {
    static let service = "NotchOverlay-openai-api-key"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var loaded = false
    nonisolated(unsafe) private static var cached: String?

    static var current: String? {
        lock.lock()
        defer { lock.unlock() }
        if !loaded {
            cached = Keychain.read(service: service)
            loaded = true
        }
        return cached
    }

    static func looksValid(_ key: String) -> Bool {
        key.hasPrefix("sk-") && key.count >= 23
            && key.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "_-".unicodeScalars.contains($0) }
    }

    @discardableResult
    static func save(_ key: String) -> Bool {
        guard Keychain.write(service: service, account: "notch", value: key) else { return false }
        lock.lock()
        cached = key
        loaded = true
        lock.unlock()
        return true
    }

    static func remove() {
        Keychain.delete(service: service)
        lock.lock()
        cached = nil
        loaded = true
        lock.unlock()
    }
}
