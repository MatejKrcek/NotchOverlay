import Foundation

/// Krátké spojení se stejným Codexem, který spravuje přihlášení (i v Keychainu).
/// Volat mimo hlavní vlákno. Nepotřebujeme přístup k tokenům ani běžící session.
enum CodexCLI {
    static var executable: URL? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let paths = path.split(separator: ":").filter { $0.hasPrefix("/") }.map { $0 + "/codex" } + [
            "~/.local/bin/codex", "/opt/homebrew/bin/codex", "/usr/local/bin/codex",
            "~/.npm-global/bin/codex", "/Applications/Codex.app/Contents/Resources/codex",
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
        ]
        return paths.lazy.map { URL(fileURLWithPath: NSString(string: $0).expandingTildeInPath) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private typealias Object = [String: Any]

    static func read(_ executable: URL) -> CodexQuota.Snapshot? {
        let process = Process()
        process.executableURL = executable
        process.arguments = ["app-server"]
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        var environment = ProcessInfo.processInfo.environment
        // npm instalace používají /usr/bin/env node, LaunchAgent má omezený PATH.
        environment["PATH"] = executable.deletingLastPathComponent().path + ":/opt/homebrew/bin:/usr/local/bin:"
            + (environment["PATH"] ?? "/usr/bin:/bin")
        process.environment = environment
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let writer = input.fileHandleForWriting, reader = output.fileHandleForReading
        defer {
            try? writer.close()
            try? reader.close()
            if process.isRunning { process.terminate() }
        }
        // Starší CLI může skončit dřív, než odešleme další požadavek.
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        let deadline = ProcessInfo.processInfo.systemUptime + 12
        var buffer = Data()
        func send(_ message: Object) -> Bool {
            do {
                var data = try JSONSerialization.data(withJSONObject: message)
                data.append(10)
                try writer.write(contentsOf: data)
                return true
            } catch { return false }
        }
        func request(_ id: Int, _ method: String, _ params: Object = [:]) -> Object? {
            guard send(["id": id, "method": method, "params": params]) else { return nil }
            // JSONL: oznámení mohou přijít mezi odpověďmi, řádek i v několika částech.
            while buffer.count < 1024 * 1024 {
                if let end = buffer.firstIndex(of: 10) {
                    let line = buffer[..<end]
                    buffer.removeSubrange(...end)
                    guard let reply = try? JSONSerialization.jsonObject(with: line) as? Object,
                          reply["id"] as? Int == id else { continue }
                    return reply["result"] as? Object
                }
                let ms = Int32((deadline - ProcessInfo.processInfo.systemUptime) * 1000)
                var fd = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
                guard ms > 0, poll(&fd, 1, ms) > 0 else { return nil }
                let chunk = reader.availableData
                guard !chunk.isEmpty else { return nil }
                buffer.append(chunk)
            }
            return nil
        }

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let client = ["name": "notch_overlay", "version": version ?? "dev"]
        guard request(0, "initialize", ["clientInfo": client]) != nil,
              send(["method": "initialized"]),
              let result = request(1, "account/read", ["refreshToken": false]) else { return nil }
        if result["account"] is NSNull { return .signedOut }
        guard let account = result["account"] as? Object, let type = account["type"] as? String else { return nil }
        if type.lowercased() == "apikey" { return .apiKey }
        var snapshot = CodexQuota.Snapshot(email: account["email"] as? String, plan: account["planType"] as? String)
        if let limits = request(2, "account/rateLimits/read") {
            let buckets = limits["rateLimitsByLimitId"] as? Object
            if let bucket = (buckets?["codex"] ?? limits["rateLimits"]) as? Object {
                snapshot.apply(bucket)
            }
        }
        return snapshot
    }
}
