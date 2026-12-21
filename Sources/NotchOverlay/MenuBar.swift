import AppKit

/// Položka v pravé části menu baru: 5h session Claude nebo Codex — využití
/// (např. „5h 16%"), volitelně čas resetu (např. „17:30"). Mód se přepíná
/// v nastavení (Off / Usage % / Reset time), viz Display.menuBarFiveHour.
final class MenuBarController: NSObject {
    static let shared = MenuBarController()

    private var item: NSStatusItem?
    private var timer: Timer?
    private var claudeWindow: QuotaWindow?
    private var signedOut = false
    /// Token Claude Code prošel — hodnota je poslední známá, ne aktuální.
    private var stale = false
    /// Hodnota z minulého běhu appky (QuotaCache), první dotaz ještě neprošel.
    private var cached = false
    private var infoItem: NSMenuItem?

    func start() { applyMode() }

    /// Po změně nastavení: vytvoří/zruší položku podle zvoleného módu.
    func applyMode() {
        guard Display.menuBarFiveHour != "off" else {
            timer?.invalidate()
            timer = nil
            if let item { NSStatusBar.system.removeStatusItem(item) }
            item = nil
            return
        }
        if Display.menuBarProvider == .codex { CodexQuota.refresh() }
        if item == nil {
            let it = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            it.menu = buildMenu()
            item = it
        }
        if timer == nil {
            // countdown tiká po půl minutě — přesnost na minuty stačí
            let t = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
                self?.render()
            }
            t.tolerance = 5
            timer = t
        }
        render()
    }

    func update(quotaState: QuotaFetchState) {
        switch quotaState {
        case .ok(let q):
            claudeWindow = q.fiveHour
            signedOut = false
            stale = false
            cached = false
        case .cached(let q, _):
            claudeWindow = q.fiveHour
            cached = true
        case .signedOut:
            signedOut = true
            stale = false
            cached = false
        case .stale:
            stale = true
        default:
            break  // přechodná chyba — držet poslední hodnotu
        }
        render()
    }

    func render() {
        guard let button = item?.button else { return }
        let reading = MenuBarReading(provider: Display.menuBarProvider, style: Display.menuBarFiveHour,
                                     claude: claudeWindow, signedOut: signedOut,
                                     stale: stale, cached: cached, codex: CodexQuota.current)
        button.attributedTitle = attributedTitle(reading.value)
        infoItem?.title = reading.detail
        button.toolTip = reading.detail
    }

    /// „5h" malým sekundárním písmem, hodnota (procenta / čas resetu) normálně.
    private func attributedTitle(_ value: String?) -> NSAttributedString {
        let valueAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.labelColor,
        ]
        guard let value else {
            return NSAttributedString(string: "–", attributes: valueAttrs)
        }
        let s = NSMutableAttributedString(string: "5h\u{2009}", attributes: [
            .font: NSFont.systemFont(ofSize: 9, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor,
            .baselineOffset: 0.5,
        ])
        s.append(NSAttributedString(string: value, attributes: valueAttrs))
        return s
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        let info = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        info.isEnabled = false
        menu.addItem(info)
        infoItem = info
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "New Brainstorm", action: #selector(newBrainstorm), keyEquivalent: ""))
        menu.items.last?.target = self
        menu.addItem(NSMenuItem(title: "Open Brainstorm", action: #selector(openBrainstorm), keyEquivalent: ""))
        menu.items.last?.target = self
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ""))
        menu.items.last?.target = self
        return menu
    }

    @objc private func openSettings() {
        MainWindowController.shared.present()
    }

    @objc private func newBrainstorm() { BrainstormWindowController.shared.present(newSession: true) }
    @objc private func openBrainstorm() { BrainstormWindowController.shared.present() }
}

/// Stav Claude se aktualizuje i při zobrazení Codexu. Nikdy nemíchat údaje obou účtů.
struct MenuBarReading {
    var value: String?
    let detail: String

    init(provider: Display.MenuBarProvider, style: String, claude: QuotaWindow?, signedOut: Bool,
         stale: Bool, cached: Bool, codex: CodexQuota.Snapshot?) {
        let name: String
        let window: QuotaWindow?
        let note: String
        switch provider {
        case .codex:
            guard let codex else { detail = "Codex: checking…"; return }
            guard let fiveHour = codex.quota?.fiveHour else { detail = "Codex: " + codex.status; return }
            name = "Codex"
            window = fiveHour
            note = codex.local ? " · last reported usage" : ""
        case .claude:
            guard !signedOut else { detail = "Claude: not signed in"; return }
            name = "Claude"
            window = claude
            note = stale ? " · stale (Claude Code token expired, waiting for refresh)"
                : cached ? " · last known value, updating…" : ""
        }
        guard let w = window, (w.resetsAt ?? .distantFuture) > Date() else {
            detail = "\(name): no active 5-hour window"
            return
        }
        let time = w.resetsAt.map { reset in
            let f = DateFormatter()
            f.dateFormat = "H:mm"
            return f.string(from: reset)
        }
        value = style == "reset" ? time : (note.isEmpty ? "" : "~") + "\(w.pct)%"
        detail = "\(name) 5h: \(w.pct)% used" + (time.map { " · resets \($0)" } ?? "") + note
    }
}
