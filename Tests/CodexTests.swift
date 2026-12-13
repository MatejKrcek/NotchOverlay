import Foundation

// Spuštění z kořene repa bez instalace aplikace (zsh nebo bash):
// swiftc -j 4 -target arm64-apple-macos13.0 Sources/NotchOverlay/[A-Z]*.swift Tests/CodexTests.swift -o bin/CodexTests && bin/CodexTests
@main
enum CodexTests {
    /// Tentýž testovací program se v podprocesu vydává za Codex CLI.
    static func serve() {
        func reply(_ json: String) {
            FileHandle.standardOutput.write(Data((json + "\n").utf8))
        }
        precondition(readLine()?.contains("initialize") == true)
        reply(#"{"id":0,"result":{}}"#)
        precondition(readLine()?.contains("initialized") == true)
        guard let line = readLine(), let request = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              request["method"] as? String == "account/read" else { exit(1) }
        reply(#"{"method":"account/updated"}"#)
        reply(#"{"id":1,"result":{"account":{"type":"chatgpt","email":"sample@example.org","planType":"plus"}}}"#)
        guard let line = readLine(), let request = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              request["method"] as? String == "account/rateLimits/read" else { exit(1) }
        reply(#"{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":77}},"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":32,"windowDurationMins":300,"resetsAt":4102444800},"secondary":{"usedPercent":86,"windowDurationMins":10080}}}}}"#)
    }

    static func main() throws {
        if CommandLine.arguments.last == "app-server" { serve(); return }
        guard let codex = CodexCLI.read(Bundle.main.executableURL!) else { fatalError("CLI read failed") }
        precondition(codex.email == "sample@example.org" && codex.plan == "plus")
        precondition(codex.quota?.fiveHour?.pct == 32 && codex.quota?.sevenDay?.pct == 86)
        let claude = QuotaWindow(pct: 11, resetsAt: nil)
        func reading(_ snapshot: CodexQuota.Snapshot?, _ style: String = "pct") -> MenuBarReading {
            MenuBarReading(provider: .codex, style: style, claude: claude, signedOut: true,
                           stale: true, cached: true, codex: snapshot)
        }
        precondition(reading(codex).value == "32%")
        let f = DateFormatter()
        f.dateFormat = "H:mm"
        precondition(reading(codex, "reset").value == f.string(from: Date(timeIntervalSince1970: 4102444800)))
        precondition(reading(.apiKey).value == nil && reading(.apiKey).detail.contains("API key"))
        precondition(reading(.signedOut).value == nil && reading(nil).value == nil)
        let back = MenuBarReading(provider: .claude, style: "pct", claude: claude, signedOut: false,
                                  stale: false, cached: true, codex: codex)
        precondition(back.value == "~11%" && back.detail.contains("Claude"))
        var weekly = CodexQuota.Snapshot()
        weekly.apply(["primary": ["usedPercent": 22.0, "windowDurationMins": 10080] as [String: Any]])
        precondition(weekly.quota?.sevenDay?.pct == 22 && reading(weekly).value == nil)
        var expired = codex
        expired.quota?.fiveHour?.resetsAt = Date.distantPast
        precondition(reading(expired).value == nil && reading(expired, "reset").value == nil)

        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sessions = home.appendingPathComponent("sessions")
        try fm.createDirectory(at: sessions, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }
        let auth = home.appendingPathComponent("auth.json")
        try Data(#"{"OPENAI_API_KEY":null,"tokens":{}}"#.utf8).write(to: auth)
        let log = #"{"payload":{"rate_limits":{"primary":{"used_percent":33.6,"window_minutes":300,"resets_at":4102444800}}}}"#
        try Data(log.utf8).write(to: sessions.appendingPathComponent("session.jsonl"))
        func local(_ date: Date) -> CodexQuota.Snapshot {
            CodexQuota.localSnapshot(auth: auth, modified: date, installed: true)
        }
        precondition(reading(local(.distantPast)).value == "~34%")
        precondition(local(.distantFuture).quota == nil)
        try Data(#"{"auth_mode":"apikey"}"#.utf8).write(to: auth)
        precondition(local(.distantPast) == .apiKey)
        print("Codex account, quota and menu bar tests passed")
    }
}
