import AppKit
import ServiceManagement

/// Nastavení appky ve stylu Nastavení systému: vlevo sekce, vpravo skupiny řádků
/// (popisek + krátké vysvětlení vlevo, ovladač vpravo). Otevře se kliknutím na appku
/// ve Finderu/Docku (reopen) nebo při ručním spuštění. Obsah se staví v kódu a přestaví
/// se při každé změně stavu (kvóty, účty, resize) — vybraná sekce i scroll to přežijí.
final class MainWindowController: NSObject, NSWindowDelegate {
    static let shared = MainWindowController()

    var isOverlayOn: (() -> Bool)?
    var setOverlayOn: ((Bool) -> Void)?
    var onSignIn: (() -> Void)?
    var onSignOutClaude: (() -> Void)?
    var onSizeChange: (() -> Void)?
    /// Stav přihlášení ke Claude ("signed in" / "not signed in" / "checking…").
    var claudeStatus: (() -> String)?
    /// Kvóty účtu, na kterém je Claude Code (běžný fetcher) — pro účet mimo rotaci.
    var currentQuota: (() -> QuotaStatus?)?

    /// Sekce v levém panelu.
    enum Pane: String, CaseIterable {
        case general, island, trackpad, accounts, usage, weather, brainstorm

        var title: String {
            switch self {
            case .general: return "General"
            case .island: return "Island"
            case .trackpad: return "Trackpad"
            case .accounts: return "Accounts"
            case .usage: return "Usage"
            case .weather: return "Weather"
            case .brainstorm: return "Brainstorm"
            }
        }
        var symbol: String {
            switch self {
            case .general: return "gearshape.fill"
            case .island: return "capsule.fill"
            case .trackpad: return "hand.tap.fill"
            case .accounts: return "person.crop.circle.fill"
            case .usage: return "chart.bar.fill"
            case .weather: return "cloud.snow.fill"
            case .brainstorm: return "brain.head.profile"
            }
        }
        var color: NSColor {
            switch self {
            case .general: return .systemGray
            case .island: return .systemIndigo
            case .trackpad: return .systemBlue
            case .accounts: return AccountBadge.tint
            case .usage: return .systemGreen
            case .weather: return .systemTeal
            case .brainstorm: return .systemPink
            }
        }
    }

    /// Vybraná sekce — pamatuje si ji i přes zavření okna a restart appky.
    private var pane: Pane {
        get { Pane(rawValue: UserDefaults.standard.string(forKey: "settingsPane") ?? "") ?? .general }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "settingsPane") }
    }

    private var window: NSWindow?
    private var appearanceObservation: NSKeyValueObservation?
    private var scrollView: NSScrollView?
    private var builtPane: Pane?

    // Ovladače aktuální sekce (ostatní sekce = nil).
    private var overlaySwitch: NSSwitch?
    private var soundsSwitch: NSSwitch?
    private var launchSwitch: NSSwitch?
    private var sizeSlider: NSSlider?
    private var panelSlider: NSSlider?
    private var quotaSwitch: NSSwitch?
    private var menuBarSwitch: NSSwitch?
    private var allAccountsSwitch: NSSwitch?
    private var spend24: NSTextField?
    private var spend7: NSTextField?
    private var spend31: NSTextField?
    private var spendYear: NSTextField?
    private let spendStats = SpendStats()
    private var spendCache: SpendSummary?
    private weak var trackpadMap: TrackpadMapView?
    /// Stav zpřístupnění při poslední stavbě sekce Trackpad.
    private var builtWithAccessibility: Bool?

    private static let defaultSize = NSSize(width: 820, height: 640)
    private static let minSize = NSSize(width: 720, height: 500)
    private let sidebarWidth: CGFloat = 220

    func windowDidBecomeKey(_ notification: Notification) {
        // Návrat z přihlášení v Terminálu, včetně účtů uložených v Keychainu.
        if showingAccounts { CodexQuota.refresh(force: true) }
        // Návrat z Nastavení systému po povolení zpřístupnění.
        if pane == .trackpad, builtWithAccessibility != AXIsProcessTrusted() {
            TrackpadController.shared.permissionChanged()
            rebuild()
        }
    }

    var showingAccounts: Bool { pane == .accounts && window?.isVisible == true }

    func present() { present(refreshAccounts: true) }

    private func present(refreshAccounts: Bool) {
        if window == nil {
            let w = NSWindow(
                contentRect: NSRect(origin: .zero, size: Self.defaultSize),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered, defer: false
            )
            w.title = "NotchOverlay"
            w.titleVisibility = .hidden
            w.titlebarAppearsTransparent = true
            w.isMovableByWindowBackground = true
            w.tabbingMode = .disallowed   // nastavení nemá mít lištu s panely
            // Prázdný sjednocený toolbar zvýší titulkovou lištu: semafory pak sedí uvnitř
            // plovoucího panelu s okrajem, ne na jeho horní hraně.
            let bar = NSToolbar(identifier: "NotchOverlaySettings")
            bar.showsBaselineSeparator = false
            w.toolbar = bar
            w.toolbarStyle = .unified
            w.isReleasedWhenClosed = false
            w.minSize = Self.minSize
            w.delegate = self
            // Nový název autosave: plovoucí panel a širší sloupec potřebují větší výchozí okno.
            if !w.setFrameUsingName("NotchOverlaySettingsV3") { w.center() }
            w.setFrameAutosaveName("NotchOverlaySettingsV3")
            window = w
            appearanceObservation = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
                DispatchQueue.main.async { self?.refresh() }
            }
        }
        if refreshAccounts { AccountRotation.shared.refreshIfStale() }
        rebuild()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        if pane == .usage { loadSpend() }
    }

    func windowDidResize(_ notification: Notification) { rebuild() }

    /// Vývojářská pomůcka: vykreslí sekce do PNG (tmavý i světlý vzhled), aby šel vzhled
    /// zkontrolovat bez snímání obrazovky: `NotchOverlay --render-settings <složka>`.
    /// Sklo za oknem se nevykreslí (nahradí ho plná barva). Účty se vynechávají — sahají do Keychainu.
    func renderPanes(to dir: String) {
        BackdropView.renderMode = true
        let saved = UserDefaults.standard.string(forKey: "settingsPane")
        // Okno se neořízne na výšku obrazovky — dlouhé sekce se vykreslí celé.
        final class TallWindow: NSWindow {
            override func constrainFrameRect(_ r: NSRect, to screen: NSScreen?) -> NSRect { r }
        }
        let w = TallWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 1900),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.isReleasedWhenClosed = false
        w.alphaValue = 0
        window = w
        w.orderFrontRegardless()
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        for (suffix, name) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            w.appearance = NSAppearance(named: name)
            for p in Pane.allCases where p != .accounts {
                pane = p
                rebuild()
                w.contentView?.layoutSubtreeIfNeeded()
                w.displayIfNeeded()
                guard let view = w.contentView, let layer = view.layer,
                      let space = CGColorSpace(name: CGColorSpace.sRGB) else { continue }
                let scale: CGFloat = 2
                let size = view.bounds.size
                guard let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
                                          bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
                ctx.scaleBy(x: scale, y: scale)
                layer.render(in: ctx)
                if let img = ctx.makeImage(),
                   let png = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: "\(dir)/\(p.rawValue)-\(suffix).png"))
                }
            }
        }
        if let saved { UserDefaults.standard.set(saved, forKey: "settingsPane") }
        else { UserDefaults.standard.removeObject(forKey: "settingsPane") }
        w.orderOut(nil)
    }

    /// Vývojářská pomůcka: skutečné okno (i se semafory a sklem) na chvíli ukáže a vyfotí
    /// ho — appka smí snímat vlastní okno bez oprávnění. `NotchOverlay --snapshot-settings <soubor.png>`.
    func snapshotWindow(to path: String, then done: @escaping () -> Void) {
        present(refreshAccounts: false)   // vývojová binárka nesahá do Keychainu
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            defer { self?.window?.orderOut(nil); done() }
            typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
            guard let w = self?.window,
                  let sym = dlsym(dlopen(nil, RTLD_NOW), "CGWindowListCreateImage") else { return }
            let capture = unsafeBitCast(sym, to: Capture.self)
            // optionIncludingWindow = 8; bestResolution = 8 (CGWindowImageOption)
            guard let img = capture(.null, 8, UInt32(w.windowNumber), 8)?.takeRetainedValue(),
                  let png = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]) else { return }
            try? png.write(to: URL(fileURLWithPath: path))
        }
    }

    /// Stav účtu se změnil mimo okno (kvóty, login) — překreslit, pokud je otevřená sekce
    /// Accounts. Jiné sekce účty neukazují a přestavba by zavřela popup nebo přerušila
    /// tažení slideru (přichází po každém pollu, cca 5 min).
    func accountsChanged() {
        guard pane == .accounts else { return }
        refresh()
    }

    /// Překreslí obsah okna (stavy účtů) bez přecentrování.
    private func refresh() {
        guard let window, window.isVisible else { return }
        rebuild()
        if pane == .usage { loadSpend() }   // sken všech přepisů — jen když je spend vidět
    }

    private func select(_ p: Pane) {
        guard p != pane else { return }
        pane = p
        rebuild()
        if p == .usage { loadSpend() }
    }

    // MARK: - Stavba okna

    private func rebuild() {
        guard let window, let frameView = window.contentView else { return }
        let size = frameView.bounds.size
        let topInset: CGFloat = 40   // pás se semafory; lišta s prázdným toolbarem je vyšší, obsah začíná dřív
        let keepScroll = builtPane == pane ? scrollView?.contentView.bounds.origin : nil

        for case let s? in [overlaySwitch, soundsSwitch, launchSwitch, quotaSwitch, menuBarSwitch,
                            allAccountsSwitch] as [NSSwitch?] {
            s.target = nil
        }
        overlaySwitch = nil; soundsSwitch = nil; launchSwitch = nil; sizeSlider = nil; panelSlider = nil
        quotaSwitch = nil; menuBarSwitch = nil; allAccountsSwitch = nil
        spend24 = nil; spend7 = nil; spend31 = nil; spendYear = nil
        trackpadMap = nil

        // Barvy vrstev (CGColor) se berou ve vzhledu okna, ne v tom, co je zrovna „current".
        var root: NSView!
        var scroll: NSScrollView!
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            let contentW = size.width - sidebarWidth
            root = BackdropView(frame: NSRect(origin: .zero, size: size), tint: pane.color,
                                glowCenter: NSPoint(x: sidebarWidth + contentW * 0.62, y: size.height))
            root.addSubview(buildSidebar(height: size.height))

            scroll = NSScrollView(frame: NSRect(x: sidebarWidth, y: 0, width: contentW, height: size.height - topInset))
            scroll.automaticallyAdjustsContentInsets = false   // jinak přidá okraj za vyšší lištu s toolbarem
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.drawsBackground = false
            scroll.contentView.drawsBackground = false
            let form = SettingsForm(width: contentW)
            form.headerSymbol = pane.symbol
            form.headerColor = pane.color
            switch pane {
            case .general: buildGeneral(form)
            case .island: buildIsland(form)
            case .trackpad: buildTrackpad(form)
            case .accounts: buildAccounts(form)
            case .usage: buildUsage(form)
            case .weather: buildWeather(form)
            case .brainstorm: buildBrainstorm(form)
            }
            scroll.documentView = form.finish(minHeight: scroll.contentSize.height)
            root.addSubview(scroll)
        }

        window.contentView = root
        scrollView = scroll
        builtPane = pane
        if let keepScroll {
            scroll.contentView.scroll(to: keepScroll)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        applyControlStates()
        if let s = spendCache { applySpend(s) }
    }

    /// Plovoucí panel se sekcemi: zaoblený, odsazený od okraje okna, semafory okna v něm.
    private func buildSidebar(height: CGFloat) -> NSView {
        let inset: CGFloat = 8
        let bar = PanelView(frame: NSRect(x: inset, y: inset, width: sidebarWidth - inset - 4, height: height - 2 * inset))
        let w = bar.frame.width

        var y = bar.frame.height - 44   // pod semafory okna
        for p in Pane.allCases {
            y -= 34
            let item = SidebarItem(frame: NSRect(x: 8, y: y, width: w - 16, height: 32),
                                   title: p.title, symbol: p.symbol, color: p.color, selected: p == pane)
            item.onClick = { [weak self] in self?.select(p) }
            bar.addSubview(item)
            y -= 2
        }

        // Dole: identita appky
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let icon = NSImageView(frame: NSRect(x: 14, y: 14, width: 30, height: 30))
        icon.image = NSApp.applicationIconImage
        bar.addSubview(icon)
        let name = NSTextField(labelWithString: "NotchOverlay")
        name.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold).rounded
        name.frame = NSRect(x: 50, y: 28, width: w - 58, height: 16)
        bar.addSubview(name)
        let ver = NSTextField(labelWithString: version.map { "Version \($0)" } ?? "")
        ver.font = .systemFont(ofSize: 10.5)
        ver.textColor = .tertiaryLabelColor
        ver.frame = NSRect(x: 50, y: 13, width: w - 58, height: 14)
        bar.addSubview(ver)
        return bar
    }

    // MARK: - Sekce

    private func buildGeneral(_ f: SettingsForm) {
        f.title("General", subtitle: "Dynamic Island for AI coding agents.")

        f.group("Overlay")
        overlaySwitch = f.switchRow("Island in the notch",
                                    detail: "Shows your agents around the notch. Hover it to open the panel.",
                                    target: self, action: #selector(toggleOverlay(_:)))
        soundsSwitch = f.switchRow("Sounds", detail: "8-bit sounds when an agent finishes or needs you.",
                                   target: self, action: #selector(toggleSounds(_:)))
        f.endGroup()

        f.group("Menu bar")
        menuBarSwitch = f.switchRow("5h session in menu bar",
                                    detail: "Show usage or reset time next to the clock.",
                                    target: self, action: #selector(toggleMenuBar(_:)))
        f.row("Provider", detail: "Use the current login for this provider.",
              control: f.segmented(["Claude", "Codex"],
                                   selected: Display.menuBarProvider == .codex ? 1 : 0,
                                   target: self, action: #selector(menuBarProviderChanged(_:))))
        f.row("Style", detail: "Choosing a style also turns the item on.",
              control: f.segmented(["Usage %", "Reset time"],
                                   selected: ["pct", "reset"].firstIndex(of: Display.menuBarFiveHourStyle) ?? 0,
                                   target: self, action: #selector(menuBarStyleChanged(_:))))
        f.endGroup()

        f.group("Startup")
        let launch = LaunchAtLogin.state
        let launchDetail: String
        if !LaunchAtLogin.canManage {
            launchDetail = "Move NotchOverlay to the Applications folder and open it from there first."
        } else if launch == .blockedBySystem {
            launchDetail = "Turned off in System Settings → General → Login Items. Switch on to open it there."
        } else {
            launchDetail = "Opens NotchOverlay in the background when you log in to your Mac."
        }
        let launchSwitch = f.switchRow("Open at login", detail: launchDetail,
                                       target: self, action: #selector(toggleLaunchAtLogin(_:)))
        launchSwitch.isEnabled = LaunchAtLogin.canManage
        launchSwitch.state = launch == .on ? .on : .off
        self.launchSwitch = launchSwitch
        let quit = f.button("Quit", target: self, action: #selector(quit(_:)))
        quit.hasDestructiveAction = true
        f.row("Quit NotchOverlay",
              detail: launch == .on
                ? "Stops the app until your next login or until you open it again."
                : "Stops the app until you open it again.",
              control: quit)
        f.endGroup()
    }

    private func buildIsland(_ f: SettingsForm) {
        f.title("Island", subtitle: "What the island shows and how big it is.")

        f.group("Size")
        let size = f.slider(min: 0.7, max: 1.5, target: self, action: #selector(sizeChanged(_:)),
                            reset: #selector(resetSize(_:)))
        sizeSlider = size.slider
        f.row("Island size", detail: "Width of the island next to the notch.", control: size.view)
        let panel = f.slider(min: 0.8, max: 1.6, target: self, action: #selector(panelSizeChanged(_:)),
                             reset: #selector(resetPanelSize(_:)))
        panelSlider = panel.slider
        f.row("Panel size", detail: "The panel that opens when you hover the island.", control: panel.view)
        f.endGroup()

        f.group("Next to the notch")
        quotaSwitch = f.switchRow("Quota in the bar", detail: "5-hour usage on the right side of the notch.",
                                  target: self, action: #selector(toggleQuota(_:)))
        f.endGroup()

        f.group("Hover panel")
        f.row("Second line", detail: "An extra line under the quota header.",
              control: f.popup(items: [("None", true), ("Codex", true), ("Fable 5", true),
                                       ("Gemini (soon)", false), ("Account rotation", true)],
                               selected: ["none", "codex", "fable", "gemini", "rotation"]
                                   .firstIndex(of: Display.headerSecondLine) ?? 0,
                               target: self, action: #selector(secondLineChanged(_:))))
        f.row("Per session", detail: "What each agent row shows after the model.",
              control: f.popup(items: [("Off", true), ("Tokens", true), ("Spend", true), ("Tokens + spend", true)],
                               selected: Self.perSessionIndex(),
                               target: self, action: #selector(perSessionChanged(_:))))
        f.endGroup()
        f.note("Claude accounts under the agents: see Accounts → Show all accounts.")
    }

    private func buildTrackpad(_ f: SettingsForm) {
        f.title("Trackpad", subtitle: "Slide along an edge. Double-tap a corner.")
        let trusted = AXIsProcessTrusted()
        builtWithAccessibility = trusted

        let mapW = f.contentWidth
        let map = TrackpadMapView(frame: NSRect(x: 0, y: 0, width: mapW, height: round(mapW / 1.7)))
        map.onChange = { [weak self] in
            TrackpadController.shared.prefsChanged()
            DispatchQueue.main.async { self?.rebuild() }   // nabídky níže ukážou novou volbu
        }
        f.custom(map)
        trackpadMap = map
        f.caption("Click an edge or a corner to change it or set it to None. Your finger shows up here while you touch the trackpad.")

        f.group()
        let on = f.switchRow("Trackpad gestures",
                             detail: TrackpadSensor.isAvailable
                                ? "Volume, brightness and the keyboard light from the edges, actions from the corners. Normal clicks, taps and scrolling keep working."
                                : "This Mac doesn't give access to its trackpad.",
                             target: self, action: #selector(toggleTrackpad(_:)))
        on.state = TrackpadPrefs.enabled ? .on : .off
        on.isEnabled = TrackpadSensor.isAvailable
        if trusted {
            f.row("Accessibility", detail: "Allowed. Corner double-taps, media keys, the system volume display and a still pointer work.",
                  detailColor: .systemGreen)
        } else {
            f.row("Accessibility",
                  detail: "Needed for corner double-taps, media keys, the system volume and brightness display, and a still pointer. Edge slides work without it. After an update, remove NotchOverlay from the list with − and add it again.",
                  control: f.button("Allow…", target: self, action: #selector(grantAccessibility(_:))),
                  detailColor: .systemOrange)
        }
        f.endGroup()

        f.group("Edges")
        for e in [TrackpadEdge.left, .right, .top, .bottom] {
            f.row(TrackpadMapView.name(e) + " edge",
                  detail: e.isVertical ? "Slide up or down along it." : "Slide left or right along it.",
                  control: edgePopup(e, f))
        }
        f.endGroup()

        f.group("Corners")
        for c in [TrackpadCorner.topLeft, .topRight, .bottomLeft, .bottomRight] {
            f.row(TrackpadMapView.name(c) + " corner",
                  detail: trusted ? "Double-tap it." : "Double-tap it. Works after you allow Accessibility.",
                  control: cornerPopup(c, f),
                  detailColor: trusted || TrackpadPrefs.corner(c) == .none ? nil : .systemOrange)
        }
        f.endGroup()

        f.group("Feel")
        f.row("Haptic ticks", detail: "The trackpad taps back on every step.",
              control: f.segmented(["Off", "Light", "Medium", "Strong"], selected: TrackpadPrefs.haptics,
                                   target: self, action: #selector(trackpadHapticsChanged(_:))))
        let sensitivity = f.slider(min: 0.5, max: 2, target: self, action: #selector(trackpadSensitivityChanged(_:)),
                                   reset: #selector(resetTrackpadSensitivity(_:)))
        sensitivity.slider.doubleValue = TrackpadPrefs.sensitivity
        f.row("Sensitivity", detail: "How far you slide for one step.", control: sensitivity.view)
        let width = f.slider(min: 5, max: 15, target: self, action: #selector(trackpadEdgeWidthChanged(_:)),
                             reset: #selector(resetTrackpadEdgeWidth(_:)))
        width.slider.doubleValue = TrackpadPrefs.edgeWidth
        f.row("Edge width", detail: "How close to the edge a slide must start.", control: width.view)
        let precise = f.switchRow("Precise sliding",
                                  detail: "Every step is a quarter step. Hold ⇧⌥ while sliding to do this once.",
                                  target: self, action: #selector(toggleTrackpadPrecise(_:)))
        precise.state = TrackpadPrefs.precise ? .on : .off
        f.endGroup()

        f.group("Set once")
        f.row("Active area", detail: "Where a slide on the left or right edge can start, from the bottom up.",
              control: f.segmented(["All", "¾", "½", "¼"],
                                   selected: [1, 0.75, 0.5, 0.25].firstIndex(of: TrackpadPrefs.activeArea) ?? 0,
                                   target: self, action: #selector(trackpadActiveAreaChanged(_:))))
        f.row("Require a key", detail: "Slides count only while you hold this key.",
              control: f.segmented(["None", "fn", "⌥"],
                                   selected: ["none", "fn", "option"].firstIndex(of: TrackpadPrefs.requireKey) ?? 0,
                                   target: self, action: #selector(trackpadRequireKeyChanged(_:))))
        let hold = f.switchRow("Keep the pointer still",
                               detail: "The pointer stays where it was while you slide along an edge.",
                               target: self, action: #selector(toggleTrackpadHoldPointer(_:)))
        hold.state = TrackpadPrefs.holdPointer ? .on : .off
        let playPause = f.switchRow("Double-tap the bottom edge",
                                    detail: trusted ? "Plays or pauses music and video."
                                        : "Plays or pauses music and video. Works after you allow Accessibility.",
                                    target: self, action: #selector(toggleTrackpadBottomDoubleTap(_:)))
        playPause.state = TrackpadPrefs.bottomDoubleTap ? .on : .off
        f.endGroup()
        if Levels.keyLightSuppressedByDaylight,
           TrackpadEdge.allCases.contains(where: { TrackpadPrefs.edge($0) == .keyLight }) {
            f.note("The room is bright, so macOS keeps the keyboard light off. The keyboard light edge works when it gets darker.")
        }
    }

    /// Nabídka funkce hrany; položky nesou stejný kód jako nabídka v mapě („edge:left:volume").
    private func edgePopup(_ e: TrackpadEdge, _ f: SettingsForm) -> NSPopUpButton {
        let p = trackpadPopup()
        let current = TrackpadPrefs.edge(e)
        for fn in [EdgeFunction.volume, .brightness, .keyLight, .tracks, .off] {
            if fn == .off { p.menu?.addItem(.separator()) }
            addTrackpadItem(p, title: fn.title, symbol: fn == .off ? "minus.circle" : fn.symbol,
                            tag: "edge:\(e.rawValue):\(fn.rawValue)", selected: fn == current)
        }
        return p
    }

    /// Nabídka akce rohu (dvojité ťuknutí).
    private func cornerPopup(_ c: TrackpadCorner, _ f: SettingsForm) -> NSPopUpButton {
        let p = trackpadPopup()
        let current = TrackpadPrefs.corner(c)
        for (i, group) in CornerAction.menuGroups.enumerated() {
            if i > 0 { p.menu?.addItem(.separator()) }
            for a in group {
                var title = a.title
                if a == .openApp, let name = TrackpadMapView.appName(TrackpadPrefs.cornerApp(c)) { title = "Open \(name)" }
                addTrackpadItem(p, title: title, symbol: a == .none ? "minus.circle" : a.symbol,
                                tag: "corner:\(c.rawValue):\(a.rawValue)", selected: a == current)
            }
        }
        return p
    }

    private func trackpadPopup() -> NSPopUpButton {
        let p = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 190, height: 25), pullsDown: false)
        p.autoenablesItems = false
        p.removeAllItems()
        p.target = self
        p.action = #selector(trackpadChoiceChanged(_:))
        return p
    }

    private func addTrackpadItem(_ p: NSPopUpButton, title: String, symbol: String, tag: String, selected: Bool) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .regular))
        item.representedObject = tag
        p.menu?.addItem(item)
        if selected { p.select(item) }
    }

    @objc private func trackpadChoiceChanged(_ sender: NSPopUpButton) {
        if let tag = sender.selectedItem?.representedObject as? String {
            _ = TrackpadMapView.apply(tag)
            TrackpadController.shared.prefsChanged()
        }
        DispatchQueue.main.async { [weak self] in self?.rebuild() }   // i po zrušené volbě aplikace
    }

    private func buildAccounts(_ f: SettingsForm) {
        f.title("Accounts", subtitle: "Claude accounts and the other agents NotchOverlay watches.")

        // Claude účty s využitím aktuálního 5h okna; ten, ze kterého se čerpá, je podbarvený.
        f.group("Claude accounts")
        let rows = AccountRotation.shared.usageRows(current: currentQuota?())
        if rows.isEmpty {
            f.row("No Claude account found", detail: "Log in to Claude Code with /login.")
        }
        for r in rows {
            let detail = r.active
                ? "In use by Claude Code."
                : "Saved for rotation."
            f.row(r.label, detail: detail,
                  icon: AccountBadge.image(size: 22, active: r.active),
                  control: SettingsForm.usageView(r), bold: r.active, pill: r.active,
                  highlighted: r.active, tooltip: r.tooltip)
        }
        allAccountsSwitch = f.switchRow(
            "Show all accounts",
            detail: "Off: only the account Claude Code uses now. On: every account added in Rotation, with its 5-hour usage — here and in the island.",
            target: self, action: #selector(toggleAllAccounts(_:)))
        f.endGroup()

        f.group("Rotation")
        let count = RotationPrefs.accounts.count
        let state = count == 0 ? "Off · no accounts added yet."
            : "\(RotationPrefs.enabled ? "On" : "Off") · \(count) account\(count == 1 ? "" : "s")."
        f.row("Account rotation",
              detail: "\(state) When an account runs out, Claude Code moves to the next one, then to Codex. Switch accounts with /login, never /logout.",
              control: f.button("Set up…", target: self, action: #selector(openRotation(_:))))
        f.endGroup()

        f.group("Usage data")
        let claudeSt = claudeStatus?() ?? "checking…"
        let claudeIn = claudeSt.hasPrefix("signed in")
        let claudeExpired = claudeSt.contains("expired")
        f.row("Claude usage",
              detail: claudeExpired
                ? "Claude Code token expired. NotchOverlay can't refresh it without logging Claude Code out. Sign in here and NotchOverlay keeps its own token fresh."
                : claudeIn ? "Signed in. Usage comes from your Claude login." : claudeSt.capitalizedFirst,
              control: f.button(claudeIn ? "Sign out" : "Sign in…", target: self,
                                action: claudeIn ? #selector(signOutClaude(_:)) : #selector(signIn(_:))),
              detailColor: claudeExpired ? .systemOrange : claudeIn ? .systemGreen : nil)
        f.endGroup()

        f.group("Codex")
        CodexQuota.refresh()
        if let codex = CodexQuota.current {
            let name = codex.email ?? "Codex CLI"
            let detail = [codex.plan?.capitalized, codex.status].compactMap { $0 }.joined(separator: " · ")
            let button = f.button(codex.signedIn ? "Sign out" : "Sign in…", target: self,
                                  action: codex.signedIn ? #selector(signOutCodex(_:)) : #selector(signInCodex(_:)))
            f.row(name, detail: detail, control: codex.login == .notInstalled ? nil : button,
                  detailColor: codex.signedIn ? .systemGreen : nil, tooltip: name)
            if let q = codex.quota, q.fiveHour != nil || q.sevenDay != nil {
                f.row("Usage", detail: "Time until each limit resets.", control: SettingsForm.usageView(q))
            }
        } else {
            f.row("Codex CLI", detail: "Checking…")
        }
        f.endGroup()

        f.group("Other agents")
        let gemini = Providers.gemini()
        f.row("Gemini CLI", detail: gemini.label.capitalizedFirst,
              control: !gemini.installed ? nil
                : f.button(gemini.signedIn ? "Sign out" : "Sign in…", target: self,
                           action: gemini.signedIn ? #selector(signOutGemini(_:)) : #selector(signInGemini(_:))),
              detailColor: gemini.signedIn ? .systemGreen : nil)
        f.endGroup()
    }

    private func buildUsage(_ f: SettingsForm) {
        f.title("Usage", subtitle: "Tokens and estimated cost of your agents.")
        f.group("Estimated spend")
        spend24 = f.valueRow("Last 24 hours")
        spend7 = f.valueRow("Last 7 days")
        spend31 = f.valueRow("Last 31 days")
        spendYear = f.valueRow("This year")
        f.endGroup()
        f.note("Estimated from local transcripts on this Mac.")
    }

    private func buildWeather(_ f: SettingsForm) {
        let mode = WeatherPrefs.mode
        let rain = mode == .rain
        f.title("Weather", subtitle: "Snow, leaves, rain or petals falling over your desktop.")

        f.group("Weather")
        let on = f.switchRow("Weather on desktop", detail: nil, target: self, action: #selector(toggleWeather(_:)))
        on.state = WeatherPrefs.enabled ? .on : .off
        f.row("Mode", control: f.popup(items: WeatherMode.allCases.map { ($0.title, true) },
                                       selected: WeatherMode.allCases.firstIndex(of: mode) ?? 0,
                                       target: self, action: #selector(weatherModeChanged(_:))))
        let halloween = f.switchRow("Halloween",
                                    detail: "Jack-o'-lanterns and ghosts in the snow. On by itself from October 30 until dawn on November 1.",
                                    target: self, action: #selector(toggleHalloween(_:)))
        halloween.state = (WeatherPrefs.halloween || (WeatherPrefs.isHalloweenSeason() && mode == .snow)) ? .on : .off
        halloween.isEnabled = mode == .snow && !WeatherPrefs.isHalloweenSeason()
        f.row("Intensity", control: f.popup(items: WeatherIntensity.allCases.map { ($0.title, true) },
                                            selected: WeatherIntensity.allCases.firstIndex(of: WeatherPrefs.intensity) ?? 1,
                                            target: self, action: #selector(weatherIntensityChanged(_:))))
        let opacity = f.slider(min: 0.2, max: 1, target: self, action: #selector(weatherOpacityChanged(_:)),
                               reset: #selector(resetWeatherOpacity(_:)))
        opacity.slider.doubleValue = WeatherPrefs.opacity
        f.row("Opacity", control: opacity.view)
        f.endGroup()

        f.group("Where it settles")
        f.row("Accumulate on", detail: rain ? "Rain doesn't pile up. It splashes at the bottom." : "Ground, Dock, window tops and widgets.",
              control: accumulateControl(rain: rain))
        let melt = f.switchRow(mode.meltTitle, detail: nil, target: self, action: #selector(toggleWeatherMelt(_:)))
        melt.state = WeatherPrefs.melt ? .on : .off
        melt.isEnabled = !rain
        let clear = f.button(mode.clearTitle, target: self, action: #selector(clearWeather(_:)))
        clear.isEnabled = !rain
        f.row("Clear the desktop", detail: "Removes everything that has piled up.", control: clear)
        f.endGroup()

        f.group("Advanced")
        let options: [(String, Bool, Selector, String)] = [
            ("Deep interaction", WeatherPrefs.deepInteraction, #selector(toggleDeepInteraction(_:)),
             "Snow also settles on a selection dragged across the desktop."),
            ("Behind windows", WeatherPrefs.behindWindows, #selector(toggleBehindWindows(_:)),
             "Draw the weather under your windows, on the desktop only."),
            ("Show over full screen", WeatherPrefs.overFullScreen, #selector(toggleOverFullScreen(_:)),
             "Keep it falling over full-screen apps."),
            ("Show in screenshots", WeatherPrefs.showInScreenshots, #selector(toggleShowInScreenshots(_:)),
             "Off: screenshots and screen sharing show your desktop without it."),
            ("Max performance", WeatherPrefs.maxPerformance, #selector(toggleMaxPerformance(_:)),
             "Full frame rate and resolution. Off: 20–30 fps at half resolution, which uses far less CPU and memory."),
        ]
        for (title, isOn, action, detail) in options {
            let s = f.switchRow(title, detail: detail, target: self, action: action)
            s.state = isOn ? .on : .off
        }
        f.endGroup()
    }

    /// Na co se sníh usazuje: zem / Dock / okna / widgety (víc voleb najednou).
    private func accumulateControl(rain: Bool) -> NSView {
        let symbols = ["arrow.down.to.line", "dock.rectangle", "macwindow", "square.grid.2x2"]
        let names = ["Ground", "Dock", "Windows", "Widgets"]
        let seg = NSSegmentedControl()
        seg.segmentCount = 4
        seg.trackingMode = .selectAny
        for i in 0..<4 {
            if let img = NSImage(systemSymbolName: symbols[i], accessibilityDescription: names[i]) {
                seg.setImage(img, forSegment: i)
            } else {
                seg.setLabel(names[i], forSegment: i)
            }
            seg.setToolTip(names[i], forSegment: i)
            seg.setWidth(34, forSegment: i)
        }
        seg.setSelected(WeatherPrefs.onGround || rain, forSegment: 0)
        seg.setSelected(WeatherPrefs.onDock, forSegment: 1)
        seg.setSelected(WeatherPrefs.onWindows, forSegment: 2)
        seg.setSelected(WeatherPrefs.onWidgets, forSegment: 3)
        // déšť se nehromadí — dole šplíchá vždycky
        seg.setEnabled(!rain, forSegment: 0)
        seg.target = self
        seg.action = #selector(weatherAccumulateChanged(_:))
        seg.sizeToFit()
        return seg
    }

    /// Index v popupu „Per session": 0 off, 1 tokens, 2 spend, 3 obojí.
    private static func perSessionIndex() -> Int {
        (Display.showSessionTokens ? 1 : 0) + (Display.showSessionSpend ? 2 : 0)
    }

    // MARK: - Spend

    /// Načte spend: čerstvou cache použije hned, jinak spustí přepočet na pozadí.
    private func loadSpend() {
        if let s = spendCache, let at = s.computedAt, Date().timeIntervalSince(at) < 60 {
            applySpend(s)
            return
        }
        spendStats.compute { [weak self] summary in
            self?.spendCache = summary
            self?.applySpend(summary)
        }
    }

    private func applySpend(_ s: SpendSummary) {
        func fmt(_ w: SpendWindow) -> String { "\(shortTokens(w.tokens)) · \(shortUSD(w.costUSD))" }
        spend24?.stringValue = fmt(s.last24h)
        spend7?.stringValue = fmt(s.last7d)
        spend31?.stringValue = fmt(s.last31d)
        spendYear?.stringValue = fmt(s.thisYear)
    }

    /// Nastaví ovládací prvky podle uložených hodnot (po každé stavbě sekce).
    private func applyControlStates() {
        overlaySwitch?.state = (isOverlayOn?() ?? true) ? .on : .off
        soundsSwitch?.state = Sounds.shared.enabled ? .on : .off
        let scale = UserDefaults.standard.double(forKey: "islandScale")
        sizeSlider?.doubleValue = scale == 0 ? 1 : scale
        let panel = UserDefaults.standard.double(forKey: "panelScale")
        panelSlider?.doubleValue = panel == 0 ? 1 : panel
        quotaSwitch?.state = Display.showQuotaInBar ? .on : .off
        menuBarSwitch?.state = Display.menuBarFiveHour != "off" ? .on : .off
        allAccountsSwitch?.state = Display.showAllAccounts ? .on : .off
    }

    // MARK: - Akce: počasí

    @objc private func toggleWeather(_ sender: NSSwitch) {
        WeatherPrefs.enabled = sender.state == .on
        WeatherController.shared.prefsChanged()
    }

    @objc private func weatherModeChanged(_ sender: NSPopUpButton) {
        WeatherPrefs.mode = WeatherMode.allCases[max(0, sender.indexOfSelectedItem)]
        WeatherController.shared.prefsChanged()
        rebuild()  // popisky Melt/Clear a dostupnost voleb se mění s módem
    }

    @objc private func toggleHalloween(_ sender: NSSwitch) {
        WeatherPrefs.halloween = sender.state == .on
        WeatherController.shared.prefsChanged()
    }

    @objc private func weatherIntensityChanged(_ sender: NSPopUpButton) {
        WeatherPrefs.intensity = WeatherIntensity.allCases[max(0, sender.indexOfSelectedItem)]
        WeatherController.shared.prefsChanged()
    }

    @objc private func weatherOpacityChanged(_ sender: NSSlider) {
        WeatherPrefs.opacity = sender.doubleValue
        WeatherController.shared.prefsChanged()
    }

    @objc private func resetWeatherOpacity(_ sender: NSButton) {
        UserDefaults.standard.removeObject(forKey: "weatherOpacity")
        WeatherController.shared.prefsChanged()
        rebuild()
    }

    @objc private func weatherAccumulateChanged(_ sender: NSSegmentedControl) {
        if WeatherPrefs.mode != .rain { WeatherPrefs.onGround = sender.isSelected(forSegment: 0) }
        WeatherPrefs.onDock = sender.isSelected(forSegment: 1)
        WeatherPrefs.onWindows = sender.isSelected(forSegment: 2)
        WeatherPrefs.onWidgets = sender.isSelected(forSegment: 3)
        WeatherController.shared.prefsChanged()
    }

    @objc private func toggleWeatherMelt(_ sender: NSSwitch) {
        WeatherPrefs.melt = sender.state == .on
        WeatherController.shared.prefsChanged()
    }

    @objc private func clearWeather(_ sender: NSButton) {
        WeatherController.shared.clear()
    }

    @objc private func toggleDeepInteraction(_ sender: NSSwitch) {
        WeatherPrefs.deepInteraction = sender.state == .on
        WeatherController.shared.prefsChanged()
    }

    @objc private func toggleBehindWindows(_ sender: NSSwitch) {
        WeatherPrefs.behindWindows = sender.state == .on
        WeatherController.shared.prefsChanged()
    }

    @objc private func toggleOverFullScreen(_ sender: NSSwitch) {
        WeatherPrefs.overFullScreen = sender.state == .on
        WeatherController.shared.prefsChanged()
    }

    @objc private func toggleShowInScreenshots(_ sender: NSSwitch) {
        WeatherPrefs.showInScreenshots = sender.state == .on
        WeatherController.shared.prefsChanged()
    }

    @objc private func toggleMaxPerformance(_ sender: NSSwitch) {
        WeatherPrefs.maxPerformance = sender.state == .on
        WeatherController.shared.prefsChanged()
    }

    // MARK: - Akce: trackpad

    private func trackpadPrefsChanged() {
        TrackpadController.shared.prefsChanged()
        trackpadMap?.needsDisplay = true
    }

    @objc private func toggleTrackpad(_ sender: NSSwitch) {
        TrackpadPrefs.enabled = sender.state == .on
        // Zapnutí bez zpřístupnění: rovnou nabídnout povolení (jinak by ťuknutí do rohu i klikala).
        if TrackpadPrefs.enabled && !AXIsProcessTrusted() { requestAccessibility() }
        trackpadPrefsChanged()
    }

    @objc private func grantAccessibility(_ sender: NSButton) {
        requestAccessibility()
    }

    private func requestAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func trackpadHapticsChanged(_ sender: NSSegmentedControl) {
        TrackpadPrefs.haptics = max(0, sender.selectedSegment)
        trackpadPrefsChanged()
    }

    @objc private func trackpadSensitivityChanged(_ sender: NSSlider) {
        TrackpadPrefs.sensitivity = sender.doubleValue
        trackpadPrefsChanged()
    }

    @objc private func resetTrackpadSensitivity(_ sender: NSButton) {
        UserDefaults.standard.removeObject(forKey: "trackpadSensitivity")
        trackpadPrefsChanged()
        rebuild()
    }

    @objc private func trackpadEdgeWidthChanged(_ sender: NSSlider) {
        TrackpadPrefs.edgeWidth = sender.doubleValue
        trackpadPrefsChanged()
    }

    @objc private func resetTrackpadEdgeWidth(_ sender: NSButton) {
        UserDefaults.standard.removeObject(forKey: "trackpadEdgeWidth")
        trackpadPrefsChanged()
        rebuild()
    }

    @objc private func toggleTrackpadPrecise(_ sender: NSSwitch) {
        TrackpadPrefs.precise = sender.state == .on
        trackpadPrefsChanged()
    }

    @objc private func trackpadActiveAreaChanged(_ sender: NSSegmentedControl) {
        TrackpadPrefs.activeArea = [1, 0.75, 0.5, 0.25][max(0, sender.selectedSegment)]
        trackpadPrefsChanged()
    }

    @objc private func trackpadRequireKeyChanged(_ sender: NSSegmentedControl) {
        TrackpadPrefs.requireKey = ["none", "fn", "option"][max(0, sender.selectedSegment)]
        trackpadPrefsChanged()
    }

    @objc private func toggleTrackpadHoldPointer(_ sender: NSSwitch) {
        TrackpadPrefs.holdPointer = sender.state == .on
        trackpadPrefsChanged()
    }

    @objc private func toggleTrackpadBottomDoubleTap(_ sender: NSSwitch) {
        TrackpadPrefs.bottomDoubleTap = sender.state == .on
        trackpadPrefsChanged()
    }

    // MARK: - Akce: overlay, zobrazení, účty

    @objc private func toggleOverlay(_ sender: NSSwitch) {
        setOverlayOn?(sender.state == .on)
    }

    @objc private func toggleSounds(_ sender: NSSwitch) {
        Sounds.shared.enabled = sender.state == .on
    }

    @objc private func toggleLaunchAtLogin(_ sender: NSSwitch) {
        let on = sender.state == .on
        // Agent existuje, ale uživatel ho vypnul v Nastavení systému — povolit jde jen tam.
        if on && LaunchAtLogin.state == .blockedBySystem {
            SMAppService.openSystemSettingsLoginItems()
            sender.state = .off
            return
        }
        do {
            try LaunchAtLogin.setEnabled(on)
        } catch {
            sender.state = on ? .off : .on
            let alert = NSAlert()
            alert.messageText = "Couldn't change Open at login"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
        refresh()   // popis řádku Quit závisí na stavu
    }

    @objc private func perSessionChanged(_ sender: NSPopUpButton) {
        let i = max(0, sender.indexOfSelectedItem)
        Display.showSessionTokens = i == 1 || i == 3
        Display.showSessionSpend = i == 2 || i == 3
        onSizeChange?()
    }

    @objc private func panelSizeChanged(_ sender: NSSlider) {
        UserDefaults.standard.set(sender.doubleValue, forKey: "panelScale")
        onSizeChange?()
    }

    @objc private func resetPanelSize(_ sender: NSButton) {
        UserDefaults.standard.removeObject(forKey: "panelScale")
        panelSlider?.doubleValue = 1
        onSizeChange?()
    }

    @objc private func toggleQuota(_ sender: NSSwitch) {
        Display.showQuotaInBar = sender.state == .on
        onSizeChange?()
    }

    @objc private func secondLineChanged(_ sender: NSPopUpButton) {
        Display.headerSecondLine = ["none", "codex", "fable", "gemini", "rotation"][max(0, sender.indexOfSelectedItem)]
        if ["codex", "rotation"].contains(Display.headerSecondLine) { CodexQuota.refresh() }
        onSizeChange?()
    }

    @objc private func toggleMenuBar(_ sender: NSSwitch) {
        Display.menuBarFiveHour = sender.state == .on ? Display.menuBarFiveHourStyle : "off"
        MenuBarController.shared.applyMode()
    }

    @objc private func menuBarProviderChanged(_ sender: NSSegmentedControl) {
        Display.menuBarProvider = sender.selectedSegment == 1 ? .codex : .claude
        MenuBarController.shared.applyMode()
    }

    /// Výběr stylu položku rovnou zapne — vybírat styl vypnuté položky nedává smysl.
    @objc private func menuBarStyleChanged(_ sender: NSSegmentedControl) {
        let style = ["pct", "reset"][max(0, sender.selectedSegment)]
        Display.menuBarFiveHourStyle = style
        Display.menuBarFiveHour = style
        menuBarSwitch?.state = .on
        MenuBarController.shared.applyMode()
    }

    @objc private func sizeChanged(_ sender: NSSlider) {
        UserDefaults.standard.set(sender.doubleValue, forKey: "islandScale")
        onSizeChange?()
    }

    @objc private func resetSize(_ sender: NSButton) {
        UserDefaults.standard.removeObject(forKey: "islandScale")
        sizeSlider?.doubleValue = 1
        onSizeChange?()
    }

    @objc private func toggleAllAccounts(_ sender: NSSwitch) {
        Display.showAllAccounts = sender.state == .on
        onSizeChange?()   // island: jiný počet řádků účtů → nová výška
        refresh()
    }

    @objc private func signIn(_ sender: NSButton) {
        onSignIn?()
    }

    @objc private func openRotation(_ sender: NSButton) {
        RotationWindowController.shared.present()
    }

    @objc private func signInCodex(_ sender: NSButton) {
        Providers.openTerminal(command: Providers.codexCommand + " login")
    }

    @objc private func signInGemini(_ sender: NSButton) {
        if let cmd = Providers.gemini().loginCommand { Providers.openLogin(command: cmd) }
    }

    @objc private func signOutClaude(_ sender: NSButton) {
        onSignOutClaude?()
        refresh()
    }

    @objc private func signOutCodex(_ sender: NSButton) {
        Providers.openTerminal(command: Providers.codexCommand + " logout")
    }

    @objc private func signOutGemini(_ sender: NSButton) {
        Providers.signOutGemini()
        refresh()
    }

    @objc private func quit(_ sender: NSButton) {
        NSApp.terminate(nil)
    }
}

private extension String {
    /// „not signed in" → „Not signed in" (stav jako věta pod popiskem).
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

// MARK: - Postranní panel

extension NSFont {
    /// Zaoblená varianta systémového písma (nadpisy).
    var rounded: NSFont {
        fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: pointSize) } ?? self
    }
}

private func isDark(_ view: NSView) -> Bool {
    view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
}

/// Pozadí okna: rozmazaná plocha za oknem (sklo) a jemná záře v barvě sekce nahoře.
/// V režimu vykreslení do PNG (bez kompozitoru) je místo skla plná barva.
final class BackdropView: NSVisualEffectView {
    static var renderMode = false

    init(frame: NSRect, tint: NSColor, glowCenter: NSPoint) {
        super.init(frame: frame)
        material = .underWindowBackground
        blendingMode = .behindWindow
        state = .active
        autoresizingMask = [.width, .height]
        let dark = NSAppearance.currentDrawing().bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if Self.renderMode {
            let solid = NSView(frame: bounds)
            solid.wantsLayer = true
            solid.layer?.backgroundColor = (dark ? NSColor(white: 0.12, alpha: 1) : NSColor(white: 0.93, alpha: 1)).cgColor
            addSubview(solid)
        }
        let r: CGFloat = 420
        let glow = NSView(frame: NSRect(x: glowCenter.x - r, y: glowCenter.y - r, width: 2 * r, height: 2 * r))
        glow.wantsLayer = true
        let g = CAGradientLayer()
        g.type = .radial
        g.frame = glow.bounds
        g.colors = [tint.withAlphaComponent(dark ? 0.20 : 0.13).cgColor, tint.withAlphaComponent(0).cgColor]
        g.startPoint = CGPoint(x: 0.5, y: 0.5)
        g.endPoint = CGPoint(x: 1, y: 1)
        glow.layer?.addSublayer(g)
        addSubview(glow)
    }

    required init?(coder: NSCoder) { fatalError() }
}

/// Plovoucí zaoblený panel (postranní panel) — tónované sklo s jemnou linkou.
private final class PanelView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 16
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        let dark = isDark(self)
        layer?.backgroundColor = (dark ? NSColor.white.withAlphaComponent(0.055) : NSColor.white.withAlphaComponent(0.55)).cgColor
        layer?.borderColor = (dark ? NSColor.white.withAlphaComponent(0.08) : NSColor.black.withAlphaComponent(0.06)).cgColor
    }
}

/// Ikona sekce: zaoblený čtverec s přechodem barvy (světlejší nahoře) a bílým symbolem.
final class IconTile: NSView {
    init(frame: NSRect, symbol: String, color: NSColor, pointSize: CGFloat, radius: CGFloat) {
        super.init(frame: frame)
        wantsLayer = true
        let g = CAGradientLayer()
        g.frame = bounds
        g.cornerRadius = radius
        g.cornerCurve = .continuous
        let top = color.blended(withFraction: 0.3, of: .white) ?? color
        let bottom = color.blended(withFraction: 0.08, of: .black) ?? color
        g.colors = [bottom.cgColor, top.cgColor]   // vrstva není flipped: y 0 = dole
        g.startPoint = CGPoint(x: 0.5, y: 0)
        g.endPoint = CGPoint(x: 0.5, y: 1)
        g.borderWidth = 0.5
        g.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        layer?.addSublayer(g)
        let img = NSImageView(frame: bounds)
        img.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: pointSize, weight: .semibold))
        img.contentTintColor = .white
        img.imageScaling = .scaleNone
        addSubview(img)
    }

    required init?(coder: NSCoder) { fatalError() }
}

/// Položka sekce: barevná ikona + název; vybraná má jemný zaoblený podklad, najetí myší taky.
private final class SidebarItem: NSView {
    var onClick: (() -> Void)?
    private let selected: Bool
    private var hover = false { didSet { needsDisplay = true } }

    init(frame: NSRect, title: String, symbol: String, color: NSColor, selected: Bool) {
        self.selected = selected
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.cornerCurve = .continuous

        let tile = IconTile(frame: NSRect(x: 6, y: (frame.height - 22) / 2, width: 22, height: 22),
                            symbol: symbol, color: color, pointSize: 11, radius: 6.5)
        addSubview(tile)

        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 13, weight: selected ? .semibold : .regular)
        label.textColor = selected ? .labelColor : NSColor.labelColor.withAlphaComponent(0.82)
        label.frame = NSRect(x: 37, y: (frame.height - 17) / 2, width: frame.width - 44, height: 17)
        addSubview(label)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self))
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        let dark = isDark(self)
        let fill: NSColor
        if selected {
            fill = dark ? .white.withAlphaComponent(0.12) : .black.withAlphaComponent(0.075)
        } else if hover {
            fill = dark ? .white.withAlphaComponent(0.055) : .black.withAlphaComponent(0.04)
        } else {
            fill = .clear
        }
        layer?.backgroundColor = fill.cgColor
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseEntered(with event: NSEvent) { hover = true }
    override func mouseExited(with event: NSEvent) { hover = false }
    override func mouseDown(with event: NSEvent) { onClick?() }
}

// MARK: - Formulář: skupiny řádků jako v Nastavení systému

private class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// Zaoblená skupina řádků (matné sklo); barvy se přepočítají při přepnutí světlý/tmavý vzhled.
private final class CardView: FlippedView {
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        let dark = isDark(self)
        layer?.backgroundColor = (dark ? NSColor.white.withAlphaComponent(0.06) : NSColor.white.withAlphaComponent(0.8)).cgColor
        layer?.borderColor = (dark ? NSColor.white.withAlphaComponent(0.075) : NSColor.black.withAlphaComponent(0.055)).cgColor
        layer?.shadowOpacity = dark ? 0 : 0.06
        layer?.shadowRadius = 10
        layer?.shadowOffset = CGSize(width: 0, height: -2)
    }
}

/// Staví sekci shora dolů: nadpis, skupiny (karty) s řádky, poznámky.
/// Obsah má omezenou šířku a je vycentrovaný — na širokém okně se karty neroztahují.
private final class SettingsForm {
    private let doc = FlippedView()
    private let x: CGFloat
    private let w: CGFloat
    private let docW: CGFloat
    private var y: CGFloat = 18
    private var card: CardView?
    private var cardH: CGFloat = 0
    private let pad: CGFloat = 16
    var headerSymbol: String?
    var headerColor: NSColor?

    init(width: CGFloat) {
        docW = width
        w = min(max(380, width - 64), 660)
        x = max(24, floor((width - w) / 2))
    }

    /// Šířka obsahu (karet).
    var contentWidth: CGFloat { w }

    func finish(minHeight: CGFloat) -> NSView {
        doc.frame = NSRect(x: 0, y: 0, width: docW, height: max(minHeight, y + 28))
        return doc
    }

    /// Hlavička sekce: velká ikona, nadpis zaoblenými písmeny, podtitulek.
    func title(_ text: String, subtitle: String? = nil) {
        var textX = x
        if let headerSymbol, let headerColor {
            let tile = IconTile(frame: NSRect(x: x, y: y, width: 46, height: 46), symbol: headerSymbol,
                                color: headerColor, pointSize: 21, radius: 12)
            doc.addSubview(tile)
            textX = x + 60
        }
        let t = NSTextField(labelWithString: text)
        t.font = NSFont.systemFont(ofSize: 24, weight: .bold).rounded
        t.frame = NSRect(x: textX, y: y + (subtitle == nil ? 10 : 1), width: w - (textX - x), height: 29)
        doc.addSubview(t)
        if let subtitle {
            let s = NSTextField(labelWithString: subtitle)
            s.font = .systemFont(ofSize: 13)
            s.textColor = .secondaryLabelColor
            s.lineBreakMode = .byTruncatingTail
            s.frame = NSRect(x: textX, y: y + 30, width: w - (textX - x), height: 17)
            doc.addSubview(s)
        }
        y += 46 + 24
    }

    func group(_ title: String? = nil) {
        if let title {
            let l = NSTextField(labelWithString: title)
            l.font = .systemFont(ofSize: 12.5, weight: .semibold)
            l.textColor = .secondaryLabelColor
            l.frame = NSRect(x: x + 6, y: y, width: w, height: 16)
            doc.addSubview(l)
            y += 22
        }
        let c = CardView(frame: NSRect(x: x, y: y, width: w, height: 0))
        c.wantsLayer = true
        c.layer?.cornerRadius = 14
        c.layer?.cornerCurve = .continuous
        c.layer?.borderWidth = 1
        card = c
        cardH = 0
        doc.addSubview(c)
    }

    func endGroup() {
        guard let card else { return }
        card.frame.size.height = cardH
        y += cardH + 26
        self.card = nil
    }

    func note(_ text: String) {
        let l = NSTextField(wrappingLabelWithString: text)
        l.font = .systemFont(ofSize: 11.5)
        l.textColor = .secondaryLabelColor
        let h = Self.height(of: l, width: w - 12)
        l.frame = NSRect(x: x + 6, y: y - 16, width: w - 12, height: h)
        doc.addSubview(l)
        y += h + 10
    }

    /// Vlastní pohled přes celou šířku obsahu (mapa trackpadu), bez karty.
    func custom(_ view: NSView) {
        view.frame.origin = NSPoint(x: x, y: y)
        view.frame.size.width = w
        doc.addSubview(view)
        y += view.frame.height + 10
    }

    /// Popisek pod vlastním pohledem, vycentrovaný.
    func caption(_ text: String) {
        let l = NSTextField(wrappingLabelWithString: text)
        l.font = .systemFont(ofSize: 11.5)
        l.textColor = .tertiaryLabelColor
        l.alignment = .center
        let h = Self.height(of: l, width: w - 40)
        l.frame = NSRect(x: x + 20, y: y, width: w - 40, height: h)
        doc.addSubview(l)
        y += h + 22
    }

    /// Řádek: [ikona] název + vysvětlení vlevo, ovladač vpravo, oddělovač nad ním.
    @discardableResult
    func row(_ title: String, detail: String? = nil, icon: NSImage? = nil, control: NSView? = nil,
             bold: Bool = false, pill: Bool = false, highlighted: Bool = false,
             detailColor: NSColor? = nil, tooltip: String? = nil) -> NSView {
        guard let card else { return NSView() }
        let cw = w
        let controlSize = control.map { $0.frame.size == .zero ? $0.fittingSize : $0.frame.size } ?? .zero
        let iconW: CGFloat = icon == nil ? 0 : 32
        let textX = pad + iconW
        let textW = cw - textX - pad - (control == nil ? 0 : controlSize.width + 14)

        let titleL = NSTextField(labelWithString: title)
        titleL.font = .systemFont(ofSize: 13, weight: bold ? .semibold : .regular)
        titleL.lineBreakMode = .byTruncatingTail
        titleL.toolTip = tooltip

        var detailL: NSTextField?
        var detailH: CGFloat = 0
        if let detail, !detail.isEmpty {
            let d = NSTextField(wrappingLabelWithString: detail)
            d.font = .systemFont(ofSize: 11.5)
            d.textColor = detailColor ?? .secondaryLabelColor
            d.toolTip = tooltip
            detailH = Self.height(of: d, width: textW)
            detailL = d
        }
        let rowH = max(50, 12 + 17 + (detailL == nil ? 0 : 3 + detailH) + 12, controlSize.height + 22)
        let row = FlippedView(frame: NSRect(x: 0, y: cardH, width: cw, height: rowH))

        if highlighted {
            let bg = NSView(frame: row.bounds.insetBy(dx: 5, dy: 4))
            bg.wantsLayer = true
            bg.layer?.cornerRadius = 10
            bg.layer?.cornerCurve = .continuous
            bg.layer?.backgroundColor = AccountBadge.tint.withAlphaComponent(0.12).cgColor
            bg.layer?.borderWidth = 1
            bg.layer?.borderColor = AccountBadge.tint.withAlphaComponent(0.35).cgColor
            row.addSubview(bg)
        }
        if cardH > 0 {
            // jemná linka od začátku textu po pravý okraj (jako v systémových seznamech)
            let sep = NSView(frame: NSRect(x: textX, y: 0, width: cw - textX - pad, height: 1))
            sep.wantsLayer = true
            sep.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.6).cgColor
            row.addSubview(sep)
        }
        if let icon {
            let iv = NSImageView(frame: NSRect(x: pad, y: (rowH - 22) / 2, width: 22, height: 22))
            iv.image = icon
            row.addSubview(iv)
        }
        let titleY = detailL == nil ? (rowH - 17) / 2 : 12
        if pill {
            let p = AccountBadge.inUsePill(scale: 1.15)
            let natural = (title as NSString).size(withAttributes: [.font: titleL.font as Any]).width
            let tw = min(ceil(natural) + 6, textW - p.frame.width - 8)
            titleL.frame = NSRect(x: textX, y: titleY, width: max(40, tw), height: 17)
            p.frame.origin = NSPoint(x: titleL.frame.maxX + 7, y: titleY + (17 - p.frame.height) / 2)
            row.addSubview(p)
        } else {
            titleL.frame = NSRect(x: textX, y: titleY, width: textW, height: 17)
        }
        row.addSubview(titleL)
        if let d = detailL {
            d.frame = NSRect(x: textX, y: 12 + 17 + 3, width: textW, height: detailH)
            row.addSubview(d)
        }
        if let control {
            control.frame = NSRect(x: cw - pad - controlSize.width, y: (rowH - controlSize.height) / 2,
                                   width: controlSize.width, height: controlSize.height)
            row.addSubview(control)
        }
        card.addSubview(row)
        cardH += rowH
        return row
    }

    // MARK: Ovladače

    func switchRow(_ title: String, detail: String?, target: AnyObject, action: Selector) -> NSSwitch {
        let s = NSSwitch()
        s.target = target
        s.action = action
        s.frame.size = s.fittingSize
        row(title, detail: detail, control: s)
        return s
    }

    func popup(items: [(title: String, enabled: Bool)], selected: Int, target: AnyObject,
               action: Selector) -> NSPopUpButton {
        let p = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 170, height: 25))
        for item in items {
            p.addItem(withTitle: item.title)
            p.lastItem?.isEnabled = item.enabled
        }
        p.autoenablesItems = false
        p.selectItem(at: selected)
        p.target = target
        p.action = action
        return p
    }

    /// Pár krátkých voleb vedle sebe — přehlednější než rozbalovací nabídka.
    func segmented(_ labels: [String], selected: Int, target: AnyObject, action: Selector) -> NSSegmentedControl {
        let s = NSSegmentedControl(labels: labels, trackingMode: .selectOne, target: target, action: action)
        s.selectedSegment = selected
        s.sizeToFit()
        return s
    }

    func button(_ title: String, target: AnyObject, action: Selector) -> NSButton {
        let b = NSButton(title: title, target: target, action: action)
        b.bezelStyle = .rounded
        b.sizeToFit()
        b.frame.size.width = max(84, b.frame.width + 8)
        return b
    }

    /// Slider + Reset vedle sebe.
    func slider(min: Double, max: Double, target: AnyObject, action: Selector,
                reset: Selector) -> (view: NSView, slider: NSSlider) {
        let box = FlippedView(frame: NSRect(x: 0, y: 0, width: 236, height: 24))
        let s = NSSlider(value: 1, minValue: min, maxValue: max, target: target, action: action)
        s.isContinuous = true
        s.frame = NSRect(x: 0, y: 1, width: 160, height: 22)
        box.addSubview(s)
        let b = NSButton(title: "Reset", target: target, action: reset)
        b.bezelStyle = .rounded
        b.controlSize = .small
        b.font = .systemFont(ofSize: 11)
        b.frame = NSRect(x: 168, y: 1, width: 68, height: 22)
        box.addSubview(b)
        return (box, s)
    }

    /// Řádek s hodnotou vpravo (spend); vrací pole hodnoty kvůli pozdější aktualizaci.
    func valueRow(_ title: String) -> NSTextField {
        let v = NSTextField(labelWithString: "…")
        v.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        v.textColor = .secondaryLabelColor
        v.alignment = .right
        v.frame.size = NSSize(width: 200, height: 17)
        row(title, control: v)
        return v
    }

    /// Limity účtu pod sebou: 5h, týden, Fable (a Opus, když ho API vrací) —
    /// název, ukazatel, procento, čas do resetu. Nad prahem rotace oranžově.
    static func usageView(_ r: AccountRotation.UsageRow) -> NSView {
        guard let q = r.quota else {
            let l = NSTextField(labelWithString: r.text)
            l.font = .systemFont(ofSize: 12)
            l.textColor = r.warning ? .systemOrange : .secondaryLabelColor
            l.alignment = .right
            l.toolTip = r.tooltip
            l.frame.size = NSSize(width: 200, height: 16)
            return l
        }
        return usageView(q, active: r.active, tooltip: r.tooltip)
    }

    static func usageView(_ q: QuotaStatus, active: Bool = true, tooltip: String? = nil) -> NSView {
        let windows: [(String, QuotaWindow?)] = [("5h", q.fiveHour), ("Week", q.sevenDay),
                                                 ("Opus", q.sevenDayOpus), ("Fable", q.sevenDayFable)]
        let lines = windows.compactMap { name, w in w.map { (name, $0) } }
        let lineH: CGFloat = 17
        let nameW: CGFloat = 40, barW: CGFloat = 96, pctW: CGFloat = 38, resetW: CGFloat = 54
        let width = nameW + 6 + barW + 8 + pctW + 8 + resetW
        let box = FlippedView(frame: NSRect(x: 0, y: 0, width: width, height: CGFloat(lines.count) * lineH))
        box.toolTip = tooltip
        let threshold = RotationPrefs.threshold
        for (i, (name, w)) in lines.enumerated() {
            let y = CGFloat(i) * lineH
            let live = (w.resetsAt ?? .distantFuture) > Date()   // reset už proběhl → okno je nové
            let pct = live ? w.pct : 0
            let hot = pct >= threshold

            let n = NSTextField(labelWithString: name)
            n.font = .systemFont(ofSize: 11, weight: .medium)
            n.textColor = .secondaryLabelColor
            n.frame = NSRect(x: 0, y: y, width: nameW, height: 15)
            box.addSubview(n)

            let track = NSView(frame: NSRect(x: nameW + 6, y: y + 5, width: barW, height: 5))
            track.wantsLayer = true
            track.layer?.cornerRadius = 2.5
            track.layer?.backgroundColor = NSColor.tertiaryLabelColor.withAlphaComponent(0.35).cgColor
            let fill = NSView(frame: NSRect(x: 0, y: 0, width: max(2, barW * CGFloat(min(max(pct, 0), 100)) / 100), height: 5))
            fill.wantsLayer = true
            fill.layer?.cornerRadius = 2.5
            fill.layer?.backgroundColor = (hot ? NSColor.systemOrange
                : active ? AccountBadge.tint : NSColor.secondaryLabelColor).cgColor
            track.addSubview(fill)
            box.addSubview(track)

            let p = NSTextField(labelWithString: "\(pct)%")
            p.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: active || hot ? .semibold : .regular)
            p.textColor = hot ? .systemOrange : active ? .labelColor : .secondaryLabelColor
            p.alignment = .right
            p.frame = NSRect(x: nameW + 6 + barW + 8, y: y, width: pctW, height: 15)
            box.addSubview(p)

            let reset = NSTextField(labelWithString: live ? (w.resetsAt.map { remainingString(until: $0) } ?? "") : "new")
            reset.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            reset.textColor = .tertiaryLabelColor
            reset.alignment = .right
            reset.frame = NSRect(x: width - resetW, y: y, width: resetW, height: 15)
            box.addSubview(reset)
        }
        return box
    }

    static func height(of label: NSTextField, width: CGFloat) -> CGFloat {
        ceil(label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 10_000)).height ?? 14)
    }
}

// MARK: - Brainstorm

extension MainWindowController {
    fileprivate func buildBrainstorm(_ f: SettingsForm) {
        BrainstormEditMenu.install()   // ⌘V do pole s klíčem
        let hasKey = BrainstormKey.current != nil
        f.title("Brainstorm", subtitle: "Talk out loud and watch your thoughts grow into a mind map.")

        f.group("Session")
        f.row("New brainstorm", detail: "Starts an empty map. The previous one stays in the history.",
              control: f.button("New", target: self, action: #selector(brainstormNew(_:))))
        f.row("Open brainstorm", detail: "Continue with your last map.",
              control: f.button("Open", target: self, action: #selector(brainstormOpen(_:))))
        f.endGroup()

        f.group("OpenAI API key")
        let box = FlippedView(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 1, width: 206, height: 22))
        field.placeholderString = hasKey ? "Paste a new key to replace it" : "sk-…"
        field.target = self
        field.action = #selector(brainstormSaveKey(_:))
        let save = f.button("Save", target: self, action: #selector(brainstormSaveKey(_:)))
        save.frame.origin = NSPoint(x: 214, y: 0)
        box.addSubview(field)
        box.addSubview(save)
        box.frame.size.width = save.frame.maxX
        f.row("API key", detail: hasKey ? "Saved in your Keychain."
                : "Needed for transcription and the map. Create one at platform.openai.com.",
              control: box)
        if hasKey {
            f.row("Remove key", detail: "Deletes the key from your Keychain.",
                  control: f.button("Remove", target: self, action: #selector(brainstormRemoveKey(_:))))
        }
        f.endGroup()
        f.note("Your speech goes only to OpenAI and is billed to your own key. Maps stay on this Mac.")

        f.group("Maps")
        f.row("Maps folder", detail: "Your maps and their history.",
              control: f.button("Show in Finder", target: self, action: #selector(brainstormShowFolder(_:))))
        f.endGroup()
    }

    @objc fileprivate func brainstormNew(_ sender: NSButton) {
        BrainstormWindowController.shared.present(newSession: true)
    }

    @objc fileprivate func brainstormOpen(_ sender: NSButton) {
        BrainstormWindowController.shared.present()
    }

    @objc fileprivate func brainstormSaveKey(_ sender: NSControl) {
        let field = sender as? NSSecureTextField
            ?? sender.superview?.subviews.compactMap { $0 as? NSSecureTextField }.first
        let key = field?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard BrainstormKey.looksValid(key) else {
            brainstormAlert("That doesn't look like an OpenAI API key.",
                            "An API key starts with sk-. Create one at platform.openai.com → API keys.")
            return
        }
        guard BrainstormKey.save(key) else {
            brainstormAlert("Couldn't save the key to Keychain.", "Try again, or check that Keychain is unlocked.")
            return
        }
        field?.stringValue = ""
        rebuild()
    }

    @objc fileprivate func brainstormRemoveKey(_ sender: NSButton) {
        BrainstormKey.remove()
        rebuild()
    }

    @objc fileprivate func brainstormShowFolder(_ sender: NSButton) {
        let dir = BrainstormServer.defaultDataDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    private func brainstormAlert(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        if let window { a.beginSheetModal(for: window) } else { a.runModal() }
    }
}
