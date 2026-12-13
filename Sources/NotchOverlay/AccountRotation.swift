import AppKit

/// Rotace účtů: víc Claude účtů + Codex v pořadí podle priority. Když aktivní
/// Claude účet dojde (5h nebo týdenní limit nad prahem), appka přepne Claude Code
/// na další Claude účet v pořadí. Když dojdou všechny Claude účty, předá to Codexu
/// (upozornění, volitelně otevře Codex v Terminálu). Po resetu limitu se vrací zpět.
///
/// Jak přepnutí funguje: Claude Code drží login v Keychain položce
/// „Claude Code-credentials" a identitu účtu v ~/.claude.json (oauthAccount).
/// Každý účet v rotaci má vlastní Keychain slot „NotchOverlay-account-<id>".
/// Přepnutí = (1) aktuální, možná Claude Codem obnovené credentials uložit zpět
/// do slotu aktivního účtu, (2) credentials cílového účtu zapsat do položky
/// Claude Code, (3) prohodit oauthAccount v ~/.claude.json.
///
/// Refresh tokeny se rotují (každé použití starý zneplatní), proto platí:
///  - token AKTIVNÍHO účtu patří Claude Code — appka ho jen čte, nikdy neobnovuje,
///  - tokeny NEAKTIVNÍCH účtů patří appce — obnovuje je a nový refresh token
///    hned zapíše zpět do slotu.

// MARK: - Keychain

enum Keychain {
    private static func run(_ args: [String]) -> (status: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        guard (try? p.run()) != nil else { return (-1, "") }
        // číst před waitUntilExit — velký výstup by jinak zablokoval pipe
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    static func read(service: String) -> String? {
        let r = run(["find-generic-password", "-s", service, "-w"])
        guard r.status == 0 else { return nil }
        let text = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// Atribut „acct" existující položky. Zápis s jiným acct by vytvořil druhou
    /// položku vedle původní — a Claude Code by dál četl tu starou.
    static func accountAttribute(service: String) -> String? {
        let r = run(["find-generic-password", "-s", service])
        guard r.status == 0 else { return nil }
        for line in r.out.split(separator: "\n") where line.contains("\"acct\"<blob>=\"") {
            guard let start = line.range(of: "<blob>=\"") else { continue }
            let rest = line[start.upperBound...]
            if let end = rest.lastIndex(of: "\"") { return String(rest[..<end]) }
        }
        return nil
    }

    @discardableResult
    static func write(service: String, account: String, value: String) -> Bool {
        run(["add-generic-password", "-U", "-a", account, "-s", service, "-w", value]).status == 0
    }

    static func delete(service: String) {
        _ = run(["delete-generic-password", "-s", service])
    }
}

// MARK: - Model + nastavení

struct ClaudeAccount: Codable, Equatable {
    var id: String
    var label: String
    var email: String?
    var accountUuid: String?
    /// oauthAccount blok z ~/.claude.json (JSON) — při přepnutí se vrací Claude Code.
    var oauthAccountJSON: String?

    var keychainService: String { "NotchOverlay-account-\(id)" }
    var orderKey: String { "claude:\(id)" }
}

enum RotationPrefs {
    private static var d: UserDefaults { .standard }
    static let codexKey = "codex"

    static var enabled: Bool {
        get { d.bool(forKey: "rotationEnabled") }
        set { d.set(newValue, forKey: "rotationEnabled") }
    }
    /// Práh využití (%) — od něj se účet bere jako vyčerpaný.
    static var threshold: Int {
        get { let v = d.integer(forKey: "rotationThreshold"); return v == 0 ? 95 : v }
        set { d.set(newValue, forKey: "rotationThreshold") }
    }
    /// Co udělat, když dojdou všechny Claude účty: "notify" / "open" (Codex v Terminálu).
    static var codexAction: String {
        get { d.string(forKey: "rotationCodexAction") ?? "notify" }
        set { d.set(newValue, forKey: "rotationCodexAction") }
    }
    static var activeId: String? {
        get { d.string(forKey: "rotationActiveId") }
        set { d.set(newValue, forKey: "rotationActiveId") }
    }
    static var accounts: [ClaudeAccount] {
        get {
            guard let data = d.data(forKey: "rotationAccounts"),
                  let list = try? JSONDecoder().decode([ClaudeAccount].self, from: data)
            else { return [] }
            return list
        }
        set { d.set(try? JSONEncoder().encode(newValue), forKey: "rotationAccounts") }
    }
    /// Pořadí priority: "claude:<id>" a "codex". Vždy obsahuje každý účet
    /// právě jednou a Codex (default na konci).
    static var order: [String] {
        get {
            let keys = accounts.map(\.orderKey)
            var o = (d.stringArray(forKey: "rotationOrder") ?? []).filter { keys.contains($0) || $0 == codexKey }
            var seen = Set<String>()
            o = o.filter { seen.insert($0).inserted }
            for k in keys where !o.contains(k) {
                // nový účet patří před Codex
                if let ci = o.firstIndex(of: codexKey) { o.insert(k, at: ci) } else { o.append(k) }
            }
            if !o.contains(codexKey) { o.append(codexKey) }
            return o
        }
        set { d.set(newValue, forKey: "rotationOrder") }
    }
}

// MARK: - Claude Code storage

enum ClaudeCodeLogin {
    static let service = "Claude Code-credentials"
    static var configPath: String { NSString(string: "~/.claude.json").expandingTildeInPath }

    static func readCreds() -> String? { Keychain.read(service: service) }

    static func writeCreds(_ raw: String) -> Bool {
        let acct = Keychain.accountAttribute(service: service) ?? NSUserName()
        return Keychain.write(service: service, account: acct, value: raw)
    }

    private static func readConfig() -> [String: Any]? {
        guard let data = FileManager.default.contents(atPath: configPath) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    static func readOAuthAccount() -> [String: Any]? {
        readConfig()?["oauthAccount"] as? [String: Any]
    }

    /// Přepíše jen klíč oauthAccount, zbytek configu zůstane.
    @discardableResult
    static func writeOAuthAccount(_ oa: [String: Any]) -> Bool {
        guard var cfg = readConfig() else { return false }
        cfg["oauthAccount"] = oa
        guard let data = try? JSONSerialization.data(
            withJSONObject: cfg, options: [.prettyPrinted, .withoutEscapingSlashes])
        else { return false }
        // Symlink (dotfiles) nepřepsat obyčejným souborem; oprávnění (0600) zachovat.
        let url = URL(fileURLWithPath: configPath).resolvingSymlinksInPath()
        let perms = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions]
        guard (try? data.write(to: url, options: .atomic)) != nil else { return false }
        if let perms { try? FileManager.default.setAttributes([.posixPermissions: perms], ofItemAtPath: url.path) }
        return true
    }
}

/// Rozparsované OAuth credentials ve tvaru Claude Code ({"claudeAiOauth": {...}}).
struct OAuthCreds {
    var raw: [String: Any]
    var oauth: [String: Any] { raw["claudeAiOauth"] as? [String: Any] ?? [:] }
    var access: String? { oauth["accessToken"] as? String }
    var refresh: String? { (oauth["refreshToken"] as? String).flatMap { $0.isEmpty ? nil : $0 } }
    var expiresAt: Date? { (oauth["expiresAt"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) } }

    init?(_ text: String) {
        guard let d = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              obj["claudeAiOauth"] is [String: Any]
        else { return nil }
        raw = obj
    }

    var json: String? {
        guard let d = try? JSONSerialization.data(withJSONObject: raw) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    /// Jen login ({"claudeAiOauth": …}) — do slotu účtu. Ostatní klíče položky
    /// Claude Code (mcpOAuth = tokeny MCP serverů) nepatří účtu a kopírovat se nemají.
    var loginOnlyJSON: String? {
        guard let d = try? JSONSerialization.data(withJSONObject: ["claudeAiOauth": oauth]) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    /// Zachová ostatní pole (scopes, subscriptionType…), přepíše jen tokeny.
    mutating func update(access: String, refresh: String, expiresAt: Date) {
        var o = oauth
        o["accessToken"] = access
        o["refreshToken"] = refresh
        o["expiresAt"] = expiresAt.timeIntervalSince1970 * 1000
        raw["claudeAiOauth"] = o
    }
}

// MARK: - Engine

final class AccountRotation {
    static let shared = AccountRotation()

    enum Health: Equatable {
        case unknown
        case ok(QuotaStatus, at: Date)
        /// Slot nemá použitelný login (refresh token neplatí) — přidat účet znovu.
        case needsLogin
        case error(String)
    }

    /// Kvóty aktivního účtu pro island/menu bar (když rotace řídí kvóty).
    var onActiveQuota: ((QuotaFetchState) -> Void)?
    /// Cokoli se změnilo (stav účtů, přepnutí) — UI se překreslí. Volá se na main.
    var onChange: (() -> Void)?
    /// Claude Code přešel na jiný účet (přepnutí appkou nebo ruční /login) — běžný
    /// fetcher kvót drží token předchozího účtu v cache a musí ho zahodit.
    var onLoginChange: (() -> Void)?
    private var loginResolved = false   // main
    /// Pracovní adresář poslední session — Codex se otevře tam.
    var latestCwd: (() -> String?)?
    /// true = QuotaFetcher stahuje kvóty tokenem Claude Code, tedy pro aktivní účet.
    /// S vypnutou rotací se pak rotace na aktivní účet neptá podruhé — usage API má
    /// na účet malý limit (sdílený s Claude Code) a po pár restartech vracelo 429.
    /// Volá se z `queue`.
    var activeQuotaFromFetcher: (() -> Bool)?
    /// Poslední kvóty od QuotaFetcheru (token Claude Code) a kdy přišly (main).
    private var fetcherQuota: (q: QuotaStatus, at: Date)?

    private(set) var health: [String: Health] = [:]       // main
    private(set) var activeId: String?                    // main
    /// main, "claude:<id>" / "codex" / nil = vše došlo. Přežije restart, ať se předání
    /// Codexu (notifikace / Terminál) neopakuje při každém spuštění appky.
    private(set) var currentTarget: String? = UserDefaults.standard.string(forKey: "rotationCurrentTarget") {
        didSet { UserDefaults.standard.set(currentTarget, forKey: "rotationCurrentTarget") }
    }
    /// Účet zvolený ručně tlačítkem Use — rotace na něm zůstane, dokud nedojde (main).
    private var pinnedId: String? = UserDefaults.standard.string(forKey: "rotationPinnedId") {
        didSet { UserDefaults.standard.set(pinnedId, forKey: "rotationPinnedId") }
    }
    /// Před prvním pollem nejsou kvóty ani aktivní účet známé — nerozhodovat (main).
    private var polledOnce = false
    /// Token aktivního účtu prošel a čeká se, až ho Claude Code obnoví (main).
    private var activeStale = false
    private(set) var lastEvent: String?                   // main, poslední přepnutí pro UI
    /// Účet, ke kterému je Claude Code přihlášený (z ~/.claude.json), obnovuje pollAll.
    /// Island ho čte každou sekundu při hoveru — config má stovky KB, proto cache.
    private(set) var currentLogin: (email: String?, uuid: String?) = (nil, nil)   // main
    /// Čte i quota queue (isPaused) — Bool, benigní race.
    private(set) var drivesQuota = false

    private let queue = DispatchQueue(label: "account-rotation", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var lastPollAll = Date.distantPast   // queue
    private let interval: TimeInterval = 300
    private let clientId = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    private var switching = false   // main
    /// Upozornění „všechny účty došly" jen jednou — i přes restart appky.
    private var notifiedAllOut = UserDefaults.standard.bool(forKey: "rotationNotifiedAllOut") {
        didSet { UserDefaults.standard.set(notifiedAllOut, forKey: "rotationNotifiedAllOut") }
    }
    /// Po dočasné chybě přepnutí (síť) další pokus nejdřív za 5 min (main).
    private var switchRetryAfter = Date.distantPast
    /// Systémové upozornění na dočasnou chybu přepnutí nejvýš jednou za hodinu (main).
    private var lastTransientNotice = Date.distantPast
    /// Běží 30s hlídání, jestli Claude Code obnovil prošlý token aktivního účtu (main).
    private var watchingToken = false

    func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 3, repeating: interval)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            // Nastavení otevřené hned po startu už kvóty obnovilo (refreshIfStale) —
            // druhý dotaz o 2 s později by jen čerpal malý limit usage API (429).
            if Date().timeIntervalSince(self.lastPollAll) < 30 { return }
            self.pollAll()
        }
        t.resume()
        timer = t
        updateDrivesQuota()
    }

    func refreshNow() { queue.async { self.pollAll() } }

    /// Obnoví kvóty aktivního účtu přes QuotaFetcher (main.swift).
    var refreshActiveQuota: (() -> Void)?

    /// Tlačítko Refresh: všechny účty. S vypnutou rotací se rotace na aktivní účet
    /// neptá (viz poll), ten proto obnoví QuotaFetcher.
    func manualRefresh() {
        refreshNow()
        if !RotationPrefs.enabled { refreshActiveQuota?() }
    }

    /// Kvóty, které QuotaFetcher stáhl tokenem Claude Code — patří aktivnímu účtu.
    /// S vypnutou rotací jsou jediným zdrojem kvót aktivního účtu (viz poll). Volat na main.
    func ingestFetcherQuota(_ q: QuotaStatus) {
        fetcherQuota = (q, Date())
        guard !drivesQuota, let id = activeId else { return }
        health[id] = .ok(q, at: Date())
        onChange?()
    }

    func settingsChanged() {
        updateDrivesQuota()
        decide()
        onChange?()
    }

    private func updateDrivesQuota() {
        drivesQuota = RotationPrefs.enabled && activeId != nil
    }

    // MARK: Účty

    /// Uloží login, ke kterému je Claude Code právě přihlášený, jako účet v rotaci.
    /// Když už v seznamu je (stejné accountUuid), jen obnoví jeho uložený login.
    func addCurrentLogin(completion: @escaping (String) -> Void) {
        queue.async {
            let msg = self.captureCurrentLogin()
            self.pollAll()
            DispatchQueue.main.async { completion(msg) }
        }
    }

    private func captureCurrentLogin() -> String {
        guard let full = ClaudeCodeLogin.readCreds(), let creds = OAuthCreds(full),
              let raw = creds.loginOnlyJSON else {
            return "Claude Code isn't logged in. Run /login in Claude Code first."
        }
        let oa = ClaudeCodeLogin.readOAuthAccount()
        // Bez accountUuid by appka nepoznala, kdy je účet aktivní, a obnovovala by
        // token, který patří Claude Code (= odhlášení Claude Code).
        guard let uuid = oa?["accountUuid"] as? String else {
            return "Couldn't tell which account Claude Code uses (no account info in ~/.claude.json). Start Claude Code once and try again."
        }
        let email = oa?["emailAddress"] as? String
        let oaJSON = oa.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
            .flatMap { String(data: $0, encoding: .utf8) }

        var accounts = RotationPrefs.accounts
        if let i = accounts.firstIndex(where: { $0.accountUuid == uuid }) {
            Keychain.write(service: accounts[i].keychainService, account: "notch", value: raw)
            accounts[i].oauthAccountJSON = oaJSON ?? accounts[i].oauthAccountJSON
            RotationPrefs.accounts = accounts
            RotationPrefs.activeId = accounts[i].id
            return "\(accounts[i].label) was already added, its login is refreshed."
        }
        let id = String(UUID().uuidString.prefix(8)).lowercased()
        let acct = ClaudeAccount(id: id, label: email ?? "Claude \(accounts.count + 1)",
                                 email: email, accountUuid: uuid, oauthAccountJSON: oaJSON)
        guard Keychain.write(service: acct.keychainService, account: "notch", value: raw) else {
            return "Couldn't save the login to Keychain."
        }
        accounts.append(acct)
        RotationPrefs.accounts = accounts
        RotationPrefs.activeId = id
        return "Added \(acct.label). To add another account, run /login in Claude Code with it and add it here again."
    }

    func remove(id: String) {
        queue.async {
            var accounts = RotationPrefs.accounts
            guard let i = accounts.firstIndex(where: { $0.id == id }) else { return }
            // Keychain slot smazat; login v Claude Code zůstává netknutý.
            Keychain.delete(service: accounts[i].keychainService)
            accounts.remove(at: i)
            RotationPrefs.accounts = accounts
            if RotationPrefs.activeId == id { RotationPrefs.activeId = nil }
            DispatchQueue.main.async {
                self.health[id] = nil
                if self.activeId == id { self.activeId = nil }
                self.settingsChanged()
            }
        }
    }

    func move(_ key: String, by delta: Int) {
        var o = RotationPrefs.order
        guard let i = o.firstIndex(of: key) else { return }
        let j = i + delta
        guard j >= 0, j < o.count else { return }
        o.swapAt(i, j)
        RotationPrefs.order = o
        pinnedId = nil   // nové pořadí = uživatel chce prioritu, ne ruční volbu
        settingsChanged()
    }

    /// Ruční přepnutí (tlačítko „Use").
    func use(id: String) {
        guard let acct = RotationPrefs.accounts.first(where: { $0.id == id }) else { return }
        guard !switching else {
            lastEvent = "Another switch is still running. Try again in a moment."
            onChange?()
            return
        }
        // Se zapnutou rotací by decide() hned vrátil účet s vyšší prioritou — ručně
        // zvolený účet proto platí, dokud nedojde.
        if RotationPrefs.enabled { pinnedId = id }
        performSwitch(to: acct, reason: "switched manually")
    }

    // MARK: Polling

    private func pollAll() {
        lastPollAll = Date()
        let accounts = RotationPrefs.accounts
        let active = resolveActiveId(accounts)
        let oa = ClaudeCodeLogin.readOAuthAccount()
        let login = (email: oa?["emailAddress"] as? String, uuid: oa?["accountUuid"] as? String)
        var fresh: [String: Health] = [:]
        var activeFromFetcher = false
        for a in accounts {
            if let h = poll(a, isActive: a.id == active) { fresh[a.id] = h }
            else { activeFromFetcher = true }
        }
        DispatchQueue.main.async {
            for (id, h) in fresh {
                // přechodná chyba / neznámo nepřepisuje poslední dobrá data
                if case .ok = self.health[id] ?? .unknown, !Self.isDefinitive(h) { continue }
                self.health[id] = h
            }
            let loginChanged = self.loginResolved && login.uuid != self.currentLogin.uuid
            // Kvóty od QuotaFetcheru patří předchozímu loginu — novému účtu je nepřiřazovat,
            // fetcher po onLoginChange stáhne nové.
            if loginChanged { self.fetcherQuota = nil }
            // Aktivní účet bez vlastního dotazu: kvóty od QuotaFetcheru (první mohly přijít
            // dřív, než byl activeId známý).
            if activeFromFetcher, let id = active, let f = self.fetcherQuota {
                self.health[id] = .ok(f.q, at: f.at)
            }
            self.activeId = active
            self.polledOnce = true
            self.activeStale = active.map { fresh[$0] == .unknown } ?? false
            if self.activeStale { self.watchActiveToken() }
            self.loginResolved = true
            self.currentLogin = login
            if loginChanged { self.onLoginChange?() }
            self.updateDrivesQuota()
            self.publishActive()
            self.decide()
            self.onChange?()
        }
    }

    private static func isDefinitive(_ h: Health) -> Bool {
        switch h {
        case .ok, .needsLogin: return true
        case .unknown, .error: return false
        }
    }

    /// Který účet z rotace má teď Claude Code. Rozhoduje accountUuid v ~/.claude.json —
    /// když se uživatel ručně přihlásil jinam, nesmíme jeho login uložit pod cizí účet.
    private func resolveActiveId(_ accounts: [ClaudeAccount]) -> String? {
        if let uuid = ClaudeCodeLogin.readOAuthAccount()?["accountUuid"] as? String {
            let match = accounts.first { $0.accountUuid == uuid }?.id
            if match != RotationPrefs.activeId { RotationPrefs.activeId = match }
            return match
        }
        let stored = RotationPrefs.activeId
        return accounts.contains { $0.id == stored } ? stored : nil
    }

    /// nil = aktivní účet se neptá sám, kvóty mu dodá QuotaFetcher (ingestFetcherQuota).
    private func poll(_ a: ClaudeAccount, isActive: Bool) -> Health? {
        guard a.accountUuid != nil else { return .needsLogin }   // starý záznam bez identity
        let token: String
        if isActive {
            // Token Claude Code jen čteme. Prošlý = Claude Code ho obnoví při dalším použití.
            guard let raw = ClaudeCodeLogin.readCreds(), let c = OAuthCreds(raw), let t = c.access
            else { return .unknown }
            if let e = c.expiresAt, e.timeIntervalSinceNow < 60 { return .unknown }
            syncActiveSlot(a, creds: c)
            // Rotace vypnutá a QuotaFetcher se ptá stejným tokenem → druhý dotaz nedělat.
            if !RotationPrefs.enabled, activeQuotaFromFetcher?() == true { return nil }
            token = t
        } else {
            switch ownedToken(a) {
            case .some(.some(let t)): token = t
            case .some(.none): return .needsLogin
            case .none: return .error("refresh failed")
            }
        }
        return fetchUsage(token: token)
    }

    /// Claude Code token aktivního účtu mezitím obnovil (refresh token se tím rotuje) —
    /// nový login uložit do slotu. Jinak by po ručním /login k jinému účtu zůstal
    /// ve slotu mrtvý token a účet by skončil jako „login expired".
    /// Identitu ověří /api/oauth/profile: během /login už může Keychain patřit jinému
    /// účtu, zatímco ~/.claude.json ještě ukazuje ten předchozí.
    /// true = slot drží aktuální login účtu (už předtím, nebo právě uložený po ověření).
    @discardableResult
    private func syncActiveSlot(_ a: ClaudeAccount, creds c: OAuthCreds) -> Bool {
        guard let refresh = c.refresh, let access = c.access, let uuid = a.accountUuid else { return false }
        let stored = Keychain.read(service: a.keychainService).flatMap { OAuthCreds($0) }
        if stored?.refresh == refresh { return true }
        guard profileUuid(token: access) == uuid, let login = c.loginOnlyJSON else { return false }
        return Keychain.write(service: a.keychainService, account: "notch", value: login)
    }

    /// Prošlý token aktivního účtu: každých 30 s se podívat, jestli ho Claude Code obnovil,
    /// a pak hned načíst kvóty (jinak by island čekal až na další 5min poll).
    private func watchActiveToken() {
        guard !watchingToken else { return }
        watchingToken = true
        queue.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self else { return }
            let creds = ClaudeCodeLogin.readCreds().flatMap { OAuthCreds($0) }
            let renewed = creds?.access != nil && (creds?.expiresAt.map { $0.timeIntervalSinceNow > 60 } ?? false)
            DispatchQueue.main.async {
                self.watchingToken = false
                guard self.activeStale else { return }
                if renewed { self.refreshNow() } else { self.watchActiveToken() }
            }
        }
    }

    /// UUID účtu, kterému patří access token (nil = nevíme: síť, 401, neznámá odpověď).
    private func profileUuid(token: String) -> String? {
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/profile")!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.timeoutInterval = 10
        let sem = DispatchSemaphore(value: 0)
        var uuid: String?
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            defer { sem.signal() }
            guard (resp as? HTTPURLResponse)?.statusCode == 200, let data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let account = obj["account"] as? [String: Any]
            else { return }
            uuid = account["uuid"] as? String
        }.resume()
        sem.wait()
        return uuid
    }

    /// Platný access token neaktivního účtu (obnoví ho, když prošel).
    /// nil = síťová chyba, .some(nil) = login je mrtvý.
    private func ownedToken(_ a: ClaudeAccount) -> String?? {
        guard let raw = Keychain.read(service: a.keychainService), var c = OAuthCreds(raw),
              let access = c.access
        else { return .some(nil) }
        if let e = c.expiresAt, e.timeIntervalSinceNow > 60 { return .some(access) }
        guard let refresh = c.refresh else { return .some(nil) }
        switch refreshToken(refresh) {
        case .ok(let newAccess, let newRefresh, let exp):
            c.update(access: newAccess, refresh: newRefresh, expiresAt: exp)
            if let json = c.json { Keychain.write(service: a.keychainService, account: "notch", value: json) }
            return .some(newAccess)
        case .invalid: return .some(nil)
        case .failed: return nil
        }
    }

    private enum RefreshResult { case ok(String, String, Date), invalid, failed }

    private func refreshToken(_ refresh: String) -> RefreshResult {
        var req = URLRequest(url: URL(string: "https://console.anthropic.com/v1/oauth/token")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "grant_type": "refresh_token", "refresh_token": refresh, "client_id": clientId,
        ])
        req.timeoutInterval = 15
        let sem = DispatchSemaphore(value: 0)
        var result = RefreshResult.failed
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            defer { sem.signal() }
            guard let http = resp as? HTTPURLResponse, let data else { return }
            if http.statusCode == 400 || http.statusCode == 401 { result = .invalid; return }
            guard http.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let access = obj["access_token"] as? String
            else { return }
            let ttl = (obj["expires_in"] as? Double) ?? 3600
            let rotated = (obj["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? refresh
            result = .ok(access, rotated, Date().addingTimeInterval(ttl))
        }.resume()
        sem.wait()
        return result
    }

    private func fetchUsage(token: String) -> Health {
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.timeoutInterval = 15
        let sem = DispatchSemaphore(value: 0)
        var h = Health.error("no response")
        URLSession.shared.dataTask(with: req) { data, resp, err in
            defer { sem.signal() }
            if let err { h = .error(err.localizedDescription); return }
            guard let http = resp as? HTTPURLResponse, let data else { return }
            switch http.statusCode {
            case 200:
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let q = QuotaFetcher.parseUsage(obj) {
                    h = .ok(q, at: Date())
                } else { h = .error("unknown response") }
            case 401: h = .needsLogin
            case 429: h = .error("rate limited")
            default: h = .error("HTTP \(http.statusCode)")
            }
        }.resume()
        sem.wait()
        return h
    }

    private func publishActive() {
        guard drivesQuota, let id = activeId else { return }
        switch health[id] ?? .unknown {
        case .ok(let q, let at): onActiveQuota?(activeStale ? .stale(since: at) : .ok(q))
        case .needsLogin: onActiveQuota?(.signedOut)
        default: break
        }
    }

    // MARK: Rozhodování

    /// Vyčerpaný = 5h nebo týdenní okno nad prahem a reset ještě nepřišel.
    static func exhaustion(_ q: QuotaStatus, threshold: Int) -> (out: Bool, until: Date?) {
        var until: Date?
        var out = false
        for w in [q.fiveHour, q.sevenDay].compactMap({ $0 }) where w.pct >= threshold {
            if let r = w.resetsAt, r <= Date() { continue }  // reset už proběhl, data jsou stará
            out = true
            if let r = w.resetsAt { until = max(until ?? r, r) }
        }
        return (out, until)
    }

    func claudeAvailable(_ id: String) -> Bool {
        switch health[id] ?? .unknown {
        case .ok(let q, _): return !Self.exhaustion(q, threshold: RotationPrefs.threshold).out
        // Aktivní účet necháváme i při prošlém tokenu nebo přechodné chybě (429, výpadek
        // sítě) — jinak by jediný neúspěšný dotaz po startu přepnul zdravý účet.
        // Neověřený nebo nedostupný neaktivní účet nevolíme.
        case .unknown, .error: return id == activeId
        case .needsLogin: return false
        }
    }

    func codexAvailable() -> Bool {
        guard let codex = CodexQuota.current, codex.signedIn else { return false }
        guard let q = codex.quota else { return true }
        return !Self.exhaustion(q, threshold: RotationPrefs.threshold).out
    }

    func codexChanged() {
        if RotationPrefs.enabled { decide() }
    }

    private func decide() {
        guard RotationPrefs.enabled, !RotationPrefs.accounts.isEmpty else {
            currentTarget = nil
            pinnedId = nil
            return
        }
        guard !switching, polledOnce else { return }
        // Claude Code je přihlášený k účtu mimo rotaci (ruční /login, odebraný účet) —
        // to je volba uživatele, rotace na ni nesahá.
        guard activeId != nil else { currentTarget = nil; return }
        if let pin = pinnedId {
            if pin == activeId, claudeAvailable(pin) {
                currentTarget = "claude:\(pin)"
                notifiedAllOut = false
                return
            }
            pinnedId = nil   // ručně zvolený účet došel → zpět na pořadí priority
        }
        let accounts = RotationPrefs.accounts
        var target: String?
        for key in RotationPrefs.order {
            if key == RotationPrefs.codexKey {
                // Dokud nedoběhne první dotaz, nehlásit vyčerpání všech účtů.
                guard CodexQuota.current != nil else { CodexQuota.refresh(); return }
                if codexAvailable() { target = key; break }
                continue
            }
            let id = String(key.dropFirst("claude:".count))
            if claudeAvailable(id) { target = key; break }
        }
        let previous = currentTarget
        currentTarget = target

        guard let target else {
            if !notifiedAllOut {
                notifiedAllOut = true
                notify("All accounts are out", body: "Claude and Codex limits are used up. Next reset: \(nextResetText()).")
                Sounds.shared.denied()
            }
            return
        }
        notifiedAllOut = false

        if target == RotationPrefs.codexKey {
            guard previous != target else { return }
            lastEvent = "Claude accounts out → Codex"
            Sounds.shared.permission()
            if RotationPrefs.codexAction == "open" {
                openCodex()
                notify("Switched to Codex", body: "All Claude accounts hit their limit. Opened Codex in Terminal.")
            } else {
                notify("Switch to Codex", body: "All Claude accounts hit their limit. Codex still has room.")
            }
            return
        }
        let id = String(target.dropFirst("claude:".count))
        if id != activeId, let acct = accounts.first(where: { $0.id == id }) {
            guard Date() >= switchRetryAfter else {
                currentTarget = previous   // po dočasné chybě přepnutí ještě čekáme
                return
            }
            let reason = previous == RotationPrefs.codexKey ? "Claude limit reset" : "previous account hit its limit"
            performSwitch(to: acct, reason: reason)
        } else if previous == RotationPrefs.codexKey {
            // Claude Code už je na správném účtu, jen se mu resetoval limit.
            let name = label(for: id) ?? "Claude"
            lastEvent = "Back on \(name) (Claude limit reset)"
            Sounds.shared.sessionStart()
            notify("Back to Claude", body: "\(name) has room again. Claude Code is ready.")
        }
    }

    private func performSwitch(to target: ClaudeAccount, reason: String) {
        guard !switching else { return }
        switching = true
        queue.async {
            let error = self.switchClaudeCode(to: target)
            self.pollAll()
            DispatchQueue.main.async {
                self.switching = false
                if let error {
                    self.lastEvent = "Switch to \(target.label) failed: \(error.message)"
                    switch error {
                    case .dead:
                        // mrtvý login vyřadit, dokud ho uživatel nepřidá znovu
                        self.health[target.id] = .needsLogin
                        self.notify("Account switch failed", body: error.message)
                    case .transient:
                        // Poslední dobrá data cíle nechat (jinak by decide() viděl „vše došlo"
                        // a spustil předání Codexu), jen další pokus odložit. Ruční Use
                        // upozorní vždy — uživatel na výsledek čeká.
                        self.switchRetryAfter = Date().addingTimeInterval(300)
                        let manual = reason == "switched manually"
                        if manual || Date().timeIntervalSince(self.lastTransientNotice) > 3600 {
                            self.lastTransientNotice = Date()
                            self.notify("Account switch failed", body: error.message)
                        }
                    }
                } else {
                    self.switchRetryAfter = .distantPast
                    self.lastEvent = "Now on \(target.label) (\(reason))"
                    Sounds.shared.sessionStart()
                    self.notify("Claude → \(target.label)",
                                body: "\(reason.prefix(1).uppercased() + reason.dropFirst()). New Claude Code sessions use this account.")
                }
                self.decide()
                self.onChange?()
            }
        }
    }

    private enum SwitchFailure {
        case dead(String)        // login účtu je mrtvý — přidat znovu
        case transient(String)   // síť, zápis — zkusit později
        var message: String {
            switch self { case .dead(let m), .transient(let m): return m }
        }
    }

    /// Běží na `queue`. Vrací nil při úspěchu.
    private func switchClaudeCode(to target: ClaudeAccount) -> SwitchFailure? {
        var accounts = RotationPrefs.accounts
        let active = resolveActiveId(accounts)
        if active == target.id { return nil }
        // Bez oauthAccount by ~/.claude.json dál ukazoval předchozí účet a appka by nový
        // login považovala za ten starý (a mohla by obnovit token, který patří Claude Code).
        guard let oaJSON = target.oauthAccountJSON, let oaData = oaJSON.data(using: .utf8),
              let targetOA = try? JSONSerialization.jsonObject(with: oaData) as? [String: Any]
        else { return .dead("account details for \(target.label) are missing. Log in with it in Claude Code and add it again.") }

        if let active, let i = accounts.firstIndex(where: { $0.id == active }) {
            // Claude Code mohl token mezitím obnovit — rotovaný refresh token uložit zpět, než
            // položku přepíšeme. Identitu ověřit (během /login už může patřit jinému účtu);
            // když to nejde, raději nepřepínat, ať o login aktivního účtu nepřijdeme.
            if let current = ClaudeCodeLogin.readCreds(), let creds = OAuthCreds(current),
               !syncActiveSlot(accounts[i], creds: creds) {
                return .transient("couldn't confirm which account Claude Code is logged in to. Trying again later.")
            }
            if let oa = ClaudeCodeLogin.readOAuthAccount(),
               let d = try? JSONSerialization.data(withJSONObject: oa) {
                accounts[i].oauthAccountJSON = String(data: d, encoding: .utf8)
            }
            RotationPrefs.accounts = accounts
        } else if ClaudeCodeLogin.readCreds() != nil {
            // Claude Code je přihlášený k účtu mimo rotaci — nejdřív ho uložit, ať o něj nepřijdeme.
            _ = captureCurrentLogin()
        }

        // Cílový token obnovit předem — Claude Code ho dostane čerstvý a od teď je jeho.
        let access: String
        switch ownedToken(target) {
        case .some(.some(let t)): access = t
        case .some(.none):
            return .dead("the saved login for \(target.label) expired. Log in with it in Claude Code and add it again.")
        case .none:
            return .transient("couldn't reach Anthropic to refresh the login for \(target.label). Trying again later.")
        }
        guard let raw = Keychain.read(service: target.keychainService), let targetCreds = OAuthCreds(raw) else {
            return .dead("no saved login for \(target.label)")
        }
        // Obnovený token se musel uložit — jinak by Claude Code dostal zneplatněný refresh token.
        guard targetCreds.access == access else {
            return .dead("couldn't save the refreshed login for \(target.label). Log in with it in Claude Code and add it again.")
        }
        var merged: [String: Any] = [:]
        let previous = ClaudeCodeLogin.readCreds()
        // Položka existuje, ale nejde přečíst (zamčený Keychain, chyba `security`) —
        // nezapisovat: přišli bychom o mcpOAuth a při chybě configu bychom ji smazali.
        if previous == nil, Keychain.accountAttribute(service: ClaudeCodeLogin.service) != nil {
            return .transient("couldn't read Claude Code's Keychain item. Trying again later.")
        }
        if let cur = previous, let d = cur.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { merged = obj }
        merged["claudeAiOauth"] = targetCreds.oauth
        guard let md = try? JSONSerialization.data(withJSONObject: merged),
              let mergedJSON = String(data: md, encoding: .utf8),
              ClaudeCodeLogin.writeCreds(mergedJSON)
        else { return .transient("couldn't write to the Claude Code Keychain item") }
        guard ClaudeCodeLogin.writeOAuthAccount(targetOA) else {
            // Keychain a ~/.claude.json se nesmí rozejít — vrátit předchozí login.
            if let previous { _ = ClaudeCodeLogin.writeCreds(previous) }
            else { Keychain.delete(service: ClaudeCodeLogin.service) }   // předtím nebyl přihlášený
            return .transient("couldn't update ~/.claude.json, Claude Code stays on the previous account")
        }
        RotationPrefs.activeId = target.id
        return nil
    }

    // MARK: Codex + upozornění

    func openCodex() {
        var cmd = Providers.codexCommand
        if let cwd = latestCwd?(), FileManager.default.fileExists(atPath: cwd) {
            cmd = "cd '\(cwd.replacingOccurrences(of: "'", with: "'\\''"))' && " + cmd
        }
        Providers.openTerminal(command: cmd)
    }

    private func nextResetText() -> String {
        var dates: [Date] = []
        for h in health.values {
            if case .ok(let q, _) = h, let u = Self.exhaustion(q, threshold: RotationPrefs.threshold).until { dates.append(u) }
        }
        if let q = CodexQuota.current?.quota, let reset = Self.exhaustion(q, threshold: RotationPrefs.threshold).until {
            dates.append(reset)
        }
        guard let next = dates.filter({ $0 > Date() }).min() else { return "unknown" }
        return "in \(remainingString(until: next))"
    }

    /// Systémová notifikace přes osascript — funguje bez entitlementů a podpisu.
    private func notify(_ title: String, body: String) {
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "display notification \"\(esc(body))\" with title \"NotchOverlay\" subtitle \"\(esc(title))\""]
        try? p.run()
    }

    // MARK: Texty pro UI

    func label(for id: String) -> String? {
        RotationPrefs.accounts.first { $0.id == id }?.label
    }

    func statusText(for id: String) -> (text: String, warning: Bool) {
        let t = RotationPrefs.threshold
        switch health[id] ?? .unknown {
        case .ok(let q, _):
            var parts: [String] = []
            if let f = q.fiveHour { parts.append("5h \(f.pct)%") }
            if let w = q.sevenDay { parts.append("week \(w.pct)%") }
            let ex = Self.exhaustion(q, threshold: t)
            if ex.out { parts.append(ex.until.map { "out, resets in \(remainingString(until: $0))" } ?? "out") }
            return (parts.joined(separator: " · "), ex.out)
        case .needsLogin:
            return ("login expired - /login with it in Claude Code, then Add again", true)
        case .error(let e):
            return ("can't check: \(e)", true)
        case .unknown:
            return (id == activeId ? "waiting for Claude Code to refresh its token" : "checking…", false)
        }
    }

    func codexStatusText() -> (text: String, warning: Bool) {
        guard let snapshot = CodexQuota.current else { return ("checking…", false) }
        guard let q = snapshot.quota, q.fiveHour != nil || q.sevenDay != nil else {
            return (snapshot.status, !snapshot.signedIn)
        }
        var parts: [String] = []
        if let f = q.fiveHour { parts.append("5h \(f.pct)%") }
        if let w = q.sevenDay { parts.append("week \(w.pct)%") }
        let ex = Self.exhaustion(q, threshold: RotationPrefs.threshold)
        if ex.out { parts.append(ex.until.map { "out, resets in \(remainingString(until: $0))" } ?? "out") }
        return (parts.joined(separator: " · "), ex.out)
    }

    /// Jedna řádka do islandu: „▸ work 40% · personal out 2h · codex 12%".
    func summaryLine() -> String {
        guard !RotationPrefs.accounts.isEmpty else { return "rotation: no accounts (Settings → Accounts → Set up…)" }
        var parts: [String] = []
        for key in RotationPrefs.order {
            let isTarget = key == currentTarget
            let mark = isTarget ? "▸" : ""
            if key == RotationPrefs.codexKey {
                var s = "\(mark)codex"
                if let pct = CodexQuota.current?.quota?.fiveHour?.pct { s += " \(pct)%" }
                parts.append(s)
                continue
            }
            let id = String(key.dropFirst("claude:".count))
            let name = shortName(label(for: id) ?? id)
            var s = "\(mark)\(name)"
            if case .ok(let q, _) = health[id] ?? .unknown {
                let ex = Self.exhaustion(q, threshold: RotationPrefs.threshold)
                if ex.out { s += ex.until.map { " out \(remainingString(until: $0))" } ?? " out" }
                else if let f = q.fiveHour { s += " \(f.pct)%" }
            }
            parts.append(s)
        }
        var line = parts.joined(separator: " · ")
        if !RotationPrefs.enabled { line = "rotation off · " + line }
        return line
    }

    /// E-mail → jen část před @, ať se řádka vejde.
    private func shortName(_ label: String) -> String {
        let base = label.split(separator: "@").first.map(String.init) ?? label
        return base.count > 12 ? String(base.prefix(11)) + "…" : base
    }
}

// MARK: - Přehled účtů pro nastavení

extension AccountRotation {
    /// Jeden přihlášený Claude účet v nastavení: e-mail, jestli na něm běží Claude Code,
    /// a využití aktuálního 5h okna.
    struct UsageRow {
        let label: String
        let active: Bool
        let text: String
        let warning: Bool
        let tooltip: String
        var fivePct: Int? = nil
        /// Všechna okna účtu (5h, týden, Fable…) pro detailní přehled v nastavení.
        var quota: QuotaStatus? = nil
    }

    /// Účty z rotace v pořadí priority. Když je Claude Code přihlášený k účtu mimo rotaci,
    /// přidá i ten — s kvótami z běžného fetcheru (`current`).
    func usageRows(current: QuotaStatus?, all: Bool = Display.showAllAccounts) -> [UsageRow] {
        let rows = allUsageRows(current: current)
        return all ? rows : Array(rows.filter(\.active).prefix(1))
    }

    private func allUsageRows(current: QuotaStatus?) -> [UsageRow] {
        let accounts = RotationPrefs.accounts
        var rows: [UsageRow] = []
        for key in RotationPrefs.order where key != RotationPrefs.codexKey {
            let id = String(key.dropFirst("claude:".count))
            guard let a = accounts.first(where: { $0.id == id }) else { continue }
            let active = id == activeId
            // Aktivní účet bez vlastních dat rotace: čísla z běžného fetcheru (hlavička).
            // Rotace měří přímo tokenem toho účtu, fetcher může číst i in-app login.
            var hasOwnData = false
            if case .ok = health[id] ?? .unknown { hasOwnData = true }
            if active, !hasOwnData, let current {
                rows.append(Self.usageRow(label: a.label, active: true, quota: current))
                continue
            }
            switch health[id] ?? .unknown {
            case .ok(let q, _):
                rows.append(Self.usageRow(label: a.label, active: active, quota: q))
            case .needsLogin:
                rows.append(UsageRow(label: a.label, active: active, text: "login expired", warning: true,
                                     tooltip: "Log in with this account in Claude Code (/login, not /logout), then add it again in Rotation."))
            case .error(let e):
                rows.append(UsageRow(label: a.label, active: active, text: "can't check", warning: true,
                                     tooltip: "Couldn't load usage: \(e)"))
            case .unknown:
                rows.append(UsageRow(label: a.label, active: active, text: "checking…", warning: false,
                                     tooltip: active ? "Waiting for Claude Code to refresh its token." : "Loading usage…"))
            }
        }
        // Claude Code na účtu, který v rotaci není.
        if let email = currentLogin.email {
            let uuid = currentLogin.uuid
            if !accounts.contains(where: { $0.accountUuid != nil && $0.accountUuid == uuid }) {
                if let current {
                    rows.insert(Self.usageRow(label: email, active: true, quota: current), at: 0)
                } else {
                    rows.insert(UsageRow(label: email, active: true, text: "checking…", warning: false,
                                         tooltip: "Loading usage…"), at: 0)
                }
            }
        }
        return rows
    }

    /// „5h 12% · resets 3h 40m". Oranžově, když je účet nad prahem rotace
    /// (5h nebo týden); týden se do textu přidá, jen když je on ten limit.
    private static func usageRow(label: String, active: Bool, quota q: QuotaStatus) -> UsageRow {
        let threshold = RotationPrefs.threshold
        var text: String
        if let f = q.fiveHour {
            if let r = f.resetsAt, r <= Date() {
                text = "5h new window"
            } else {
                text = "5h \(f.pct)%"
                if let r = f.resetsAt { text += " · resets \(remainingString(until: r))" }
            }
        } else {
            text = "5h no data"
        }
        if let w = q.sevenDay, w.pct >= threshold, (w.resetsAt ?? .distantFuture) > Date() {
            text = (q.fiveHour.map { "5h \($0.pct)%" } ?? "5h –") + " · week \(w.pct)%"
        }
        var tip: [String] = []
        if let f = q.fiveHour {
            tip.append("5-hour window: \(f.pct)%" + (f.resetsAt.map { ", resets in \(remainingString(until: $0))" } ?? ""))
        }
        if let w = q.sevenDay {
            tip.append("Weekly: \(w.pct)%" + (w.resetsAt.map { ", resets in \(remainingString(until: $0))" } ?? ""))
        }
        if active { tip.append("Claude Code is logged in with this account.") }
        return UsageRow(label: label, active: active, text: text,
                        warning: exhaustion(q, threshold: threshold).out,
                        tooltip: tip.joined(separator: "\n"),
                        fivePct: q.fiveHour.flatMap { f in (f.resetsAt ?? .distantFuture) > Date() ? f.pct : 0 },
                        quota: q)
    }

    private static var lastOnDemandRefresh = Date.distantPast

    /// Otevření nastavení: obnovit kvóty, když jsou starší než `maxAge`.
    /// Nejvýš jednou za minutu — usage API při častém dotazování vrací 429.
    func refreshIfStale(maxAge: TimeInterval = 120) {
        let accounts = RotationPrefs.accounts
        guard !accounts.isEmpty, Date().timeIntervalSince(Self.lastOnDemandRefresh) > 60 else { return }
        let stale = accounts.contains { a in
            if case .ok(_, let at) = health[a.id] ?? .unknown { return Date().timeIntervalSince(at) > maxAge }
            return true
        }
        guard stale else { return }
        Self.lastOnDemandRefresh = Date()
        refreshNow()
    }
}
