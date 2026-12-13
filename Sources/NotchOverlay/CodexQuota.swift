import Foundation

enum CodexQuota {
    struct Snapshot: Equatable {
        enum Login { case notInstalled, signedOut, apiKey, account }
        var login: Login = .account
        var email: String?
        var plan: String?
        var quota: QuotaStatus?
        var local = false

        static let signedOut = Snapshot(login: .signedOut)
        static let apiKey = Snapshot(login: .apiKey)
        var signedIn: Bool { login == .apiKey || login == .account }

        var status: String {
            switch login {
            case .notInstalled: return "Codex is not installed"
            case .signedOut: return "Not signed in"
            case .apiKey: return "API key · no 5-hour limit"
            case .account:
                if quota == nil { return "Usage unavailable" }
                if quota?.fiveHour == nil { return "No active 5-hour window" }
                return local ? "Last reported usage" : "Signed in"
            }
        }

        /// App server používá camelCase, lokální session snake_case. Některé plány
        /// mají jen týdenní okno — neurčovat délku jen podle pořadí.
        mutating func apply(_ limits: [String: Any]) {
            if let id = limits["limitId"] as? String ?? limits["limit_id"] as? String, id != "codex" { return }
            plan = limits["planType"] as? String ?? limits["plan_type"] as? String ?? plan
            var q = QuotaStatus()
            for (key, fallback) in [("primary", 300), ("secondary", 10080)] {
                guard let w = limits[key] as? [String: Any],
                      let used = (w["usedPercent"] ?? w["used_percent"]) as? Double, used.isFinite else { continue }
                let seconds = (w["resetsAt"] ?? w["resets_at"]) as? Double
                let reset = seconds.map(Date.init(timeIntervalSince1970:))
                if let reset, reset <= Date() { continue }
                let window = QuotaWindow(pct: Int(min(100, max(0, used.rounded()))), resetsAt: reset)
                switch (w["windowDurationMins"] ?? w["window_minutes"]) as? Int ?? fallback {
                case 300: q.fiveHour = window
                case 10080: q.sevenDay = window
                default: break
                }
            }
            quota = q
        }
    }

    static var home: URL {
        if let path = ProcessInfo.processInfo.environment["CODEX_HOME"], path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
    }

    // Stav UI na hlavním vlákně. Jeden dotaz sdílí menu bar, účty, island i rotace.
    private(set) static var current: Snapshot?
    static var onChange: (() -> Void)?
    private static var loading = false
    private static var lastRead = Date.distantPast
    private static var lastLoginChange: Date?

    static func refresh(force: Bool = false) {
        guard !loading else { return }
        let auth = home.appendingPathComponent("auth.json")
        let modified = (try? auth.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        let changed = modified != lastLoginChange
        guard force || changed || Date().timeIntervalSince(lastRead) >= 60 else { return }
        loading = true
        lastLoginChange = modified
        if changed, current != nil {
            current = nil
            // refresh se může volat při stavbě okna, nepřestavovat ho rekurzivně.
            DispatchQueue.main.async { onChange?() }
        }
        DispatchQueue.global(qos: .utility).async {
            let cli = CodexCLI.executable
            let snapshot = cli.flatMap(CodexCLI.read) ?? localSnapshot(auth: auth, modified: modified, installed: cli != nil)
            DispatchQueue.main.async {
                loading = false
                // Uživatel se mohl odhlásit nebo změnit účet během síťového dotazu.
                let latest = home.appendingPathComponent("auth.json")
                let date = (try? latest.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                guard date == modified else { refresh(); return }
                lastRead = Date()
                guard current != snapshot else { return }
                current = snapshot
                onChange?()
            }
        }
    }

    /// Starší instalace bez app-serveru. Nikdy nepoužít data relace starší než
    /// aktuální přihlášení ani přebít explicitní odhlášení vrácené z CLI.
    static func localSnapshot(auth: URL, modified: Date?, installed: Bool) -> Snapshot {
        guard let modified, let data = try? Data(contentsOf: auth),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return installed ? .signedOut : Snapshot(login: .notInstalled)
        }
        let mode = (obj["auth_mode"] as? String)?.lowercased()
        if mode == "apikey" || (mode == nil && obj["OPENAI_API_KEY"] is String) { return .apiKey }
        guard mode == "chatgpt" || obj["tokens"] is [String: Any] else { return .signedOut }
        var snapshot = Snapshot(local: true)
        let root = auth.deletingLastPathComponent().appendingPathComponent("sessions")
        guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey])
        else { return snapshot }
        var newest: URL?
        var since = modified
        for case let file as URL in files where file.pathExtension == "jsonl" {
            guard let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                  date >= since else { continue }
            newest = file
            since = date
        }
        guard let newest, let fh = try? FileHandle(forReadingFrom: newest) else { return snapshot }
        defer { try? fh.close() }
        let size = (try? fh.seekToEnd()) ?? 0
        let tail: UInt64 = 256 * 1024
        try? fh.seek(toOffset: size > tail ? size - tail : 0)
        guard let data = try? fh.readToEnd() else { return snapshot }
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n").reversed()
            where line.contains("\"rate_limits\"") {
            guard let event = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let limits = ((event["payload"] as? [String: Any]) ?? event)["rate_limits"] as? [String: Any]
            else { continue }
            if let time = event["timestamp"] as? String, let date = parseISO(time), date < modified { break }
            snapshot.apply(limits)
            if snapshot.quota != nil { break }
        }
        return snapshot
    }
}
