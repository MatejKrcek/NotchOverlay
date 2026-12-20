import AppKit

extension Notification.Name {
    /// Poloha prstu pro živou mapu v nastavení (userInfo "x","y"; bez nich = prst zvednut).
    static let trackpadLive = Notification.Name("NotchOverlay.trackpadLive")
    /// Gesto proběhlo (userInfo "edge" / "corner" / "active").
    static let trackpadGesture = Notification.Name("NotchOverlay.trackpadGesture")
}

/// Gesta trackpadu: tah po hraně (hlasitost, jas, podsvícení, skladby) a dvojité ťuknutí
/// do rohu. Snímky přicházejí na vlákně knihovny, rozpoznávání běží tam pod zámkem,
/// akce se provádějí na hlavním vlákně.
///
/// Se zpřístupněním běží i event tap na vlastním vlákně:
/// - zadrží klik z „ťuknutí pro kliknutí" v rohu, dokud se nerozhodne, jestli jde o dvojité
///   ťuknutí (to klik zahodí, jinak se klik pošle dál se zpožděním ~0,3 s),
/// - při tahu po hraně zahazuje pohyb myši, aby kurzor stál.
/// Obojí má pojistky: zadržený klik nejpozději za 0,8 s odejde, zmrazený kurzor se uvolní,
/// když 0,4 s nepřijde snímek.
final class TrackpadController {
    static let shared = TrackpadController()

    private let lock = NSLock()
    private var recognizers: [Int: GestureRecognizer] = [:]
    private var lastContactCount: [Int: Int] = [:]
    private var tickPlannedFor: [Int: Double] = [:]
    private var baseConfig = GestureConfig()
    /// Tap běží (Zpřístupnění). Bez něj se rohy a dvojité ťuknutí na spodní hraně vypínají:
    /// fyzický dvojklik by se nedal odlišit a ťuknutí by navíc klikla pod kurzorem.
    private var tapActive = false
    private var loggedTwoFingers = false
    private var functions: [TrackpadEdge: EdgeFunction] = [:]
    private var actions: [TrackpadCorner: CornerAction] = [:]
    private var requireFlags: CGEventFlags = []
    private var holdPointer = true
    private var running = false

    // event tap (zámek: held, pointerFrozen)
    private var tapPort: CFMachPort?
    private var tapRunLoop: CFRunLoop?
    private var held: [CGEvent] = []
    private var heldSince = 0.0
    private var pointerFrozen = false
    private var frozenAt: CGPoint?
    private var touchStartCursor: CGPoint?
    private var lastFrameTime = 0.0
    private var loggedFirstFrame = false
    private var activity: NSObjectProtocol?

    // živá mapa
    private var liveObservers = 0
    private var liveWanted = false
    private var lastLivePost = 0.0

    private static let replayMarker: Int64 = 0x4E4F_5443
    private static var debug = UserDefaults.standard.bool(forKey: "trackpadDebug")
    private static let logQueue = DispatchQueue(label: "NotchOverlay.trackpad.log")

    var isRunning: Bool { running }
    var hasEventTap: Bool { tapPort != nil }

    // MARK: Řízení

    /// Při startu appky a po každé změně nastavení.
    func prefsChanged() {
        Self.debug = UserDefaults.standard.bool(forKey: "trackpadDebug")
        reloadPrefs()
        if TrackpadPrefs.enabled && TrackpadSensor.isAvailable {
            if !running { start() } else { updateTap() }
        } else if running {
            stop()
        }
    }

    /// Zpřístupnění se mohlo změnit (návrat z Nastavení systému).
    func permissionChanged() {
        guard running else { return }
        updateTap()
    }

    private func start() {
        running = true
        let sensor = TrackpadSensor.shared
        sensor.onFrame = { [weak self] frame in self?.handle(frame) }
        sensor.onDevicesChange = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.recognizers = [:]
            self.lastContactCount = [:]
            let unfreeze = self.pointerFrozen
            self.lock.unlock()
            if unfreeze { self.unfreezePointer() }
        }
        sensor.start()
        updateTap()
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                         reason: "Trackpad gestures")
        Self.log("start: accessibility=\(AXIsProcessTrusted())")
    }

    private func stop() {
        running = false
        TrackpadSensor.shared.stop()
        TrackpadSensor.shared.onFrame = nil
        removeTap()
        lock.lock()
        let toPost = takeHeld(replay: true)
        recognizers = [:]
        lastContactCount = [:]
        let unfreeze = pointerFrozen
        lock.unlock()
        post(toPost)
        if unfreeze { unfreezePointer() }
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        Self.log("stop")
    }

    private func reloadPrefs() {
        var c = GestureConfig()
        c.edgeWidth = TrackpadPrefs.edgeWidth
        c.step = 3.4 / max(0.25, TrackpadPrefs.sensitivity)
        c.activeArea = TrackpadPrefs.activeArea
        c.bottomDoubleTap = TrackpadPrefs.bottomDoubleTap
        var fns: [TrackpadEdge: EdgeFunction] = [:]
        for e in TrackpadEdge.allCases {
            let f = TrackpadPrefs.edge(e)
            fns[e] = f
            if f.isLevel { c.slideEdges.insert(e) }
            if f == .tracks { c.swipeEdges.insert(e) }
        }
        var acts: [TrackpadCorner: CornerAction] = [:]
        for corner in TrackpadCorner.allCases {
            let a = TrackpadPrefs.corner(corner)
            acts[corner] = a
            if a != .none, a != .openApp || TrackpadPrefs.cornerApp(corner) != nil { c.corners.insert(corner) }
        }
        let flags: CGEventFlags
        switch TrackpadPrefs.requireKey {
        case "fn": flags = .maskSecondaryFn
        case "option": flags = .maskAlternate
        default: flags = []
        }
        lock.lock()
        baseConfig = c
        functions = fns
        actions = acts
        requireFlags = flags
        holdPointer = TrackpadPrefs.holdPointer
        applyConfigLocked()
        lock.unlock()
    }

    /// Volat se zámkem.
    private func effectiveConfigLocked(device: Int) -> GestureConfig {
        var c = baseConfig
        if !tapActive {
            c.corners = []
            c.bottomDoubleTap = false
        }
        let size = TrackpadSensor.shared.size(of: device)
        c.width = size.w
        c.height = size.h
        return c
    }

    /// Volat se zámkem.
    private func applyConfigLocked() {
        for (device, r) in recognizers { r.config = effectiveConfigLocked(device: device) }
    }

    // MARK: Živá mapa

    func addLiveObserver() {
        liveObservers += 1
        lock.lock(); liveWanted = true; lock.unlock()
    }

    func removeLiveObserver() {
        liveObservers = max(0, liveObservers - 1)
        lock.lock(); liveWanted = liveObservers > 0; lock.unlock()
    }

    // MARK: Snímky (vlákno knihovny)

    private func handle(_ frame: TrackpadSensor.Frame) {
        // Začátek doteku: poloha kurzoru a modifikátory se ptají WindowServeru. Ten může čekat
        // na vlákno tapu, které bere stejný zámek — proto se čtou mimo zámek.
        lock.lock()
        let previous = lastContactCount[frame.device] ?? 0
        lastContactCount[frame.device] = frame.contacts.count
        let flagsWanted = requireFlags
        lock.unlock()
        let touchStarts = previous == 0 && !frame.contacts.isEmpty
        let startCursor = touchStarts ? CGEvent(source: nil)?.location : nil
        let keyHeld = touchStarts && !flagsWanted.isEmpty
            ? CGEventSource.flagsState(.combinedSessionState).contains(flagsWanted) : nil

        lock.lock()
        let rec: GestureRecognizer
        if let r = recognizers[frame.device] {
            rec = r
        } else {
            rec = GestureRecognizer(config: effectiveConfigLocked(device: frame.device))
            recognizers[frame.device] = rec
        }
        if touchStarts {
            touchStartCursor = startCursor
            if let keyHeld { rec.config.slidesAllowed = keyHeld }
        }
        lastFrameTime = frame.time
        if Self.debug, !loggedTwoFingers, frame.contacts.count >= 2 {
            loggedTwoFingers = true
            Self.log("first two-finger frame: " + frame.contacts.map { String(format: "(%.2f, %.2f)", $0.x, $0.y) }.joined(separator: " "))
        }
        if !loggedFirstFrame, !frame.contacts.isEmpty {
            loggedFirstFrame = true
            Self.log("first touch: \(frame.contacts.count) finger(s) at \(String(format: "%.2f, %.2f", frame.contacts[0].x, frame.contacts[0].y))")
        }
        let events = rec.process(time: frame.time, contacts: frame.contacts.map { ($0.x, $0.y) })
        var toPost: [CGEvent] = []
        for case let .releaseClicks(replay) in events {
            toPost += takeHeld(replay: replay)
        }
        // kontrola okna druhého ťuknutí: jednou pro každé nové čekající ťuknutí
        var planTick = false
        if let lift = rec.pendingLiftTime, tickPlannedFor[frame.device] != lift {
            tickPlannedFor[frame.device] = lift
            planTick = true
        }
        let tapGap = rec.config.doubleTapGap
        let live = liveWanted && (frame.time - lastLivePost > 1.0 / 60 || frame.contacts.isEmpty != (previous == 0))
        if live { lastLivePost = frame.time }
        lock.unlock()

        post(toPost)
        if planTick { scheduleTick(after: tapGap + 0.03) }
        if live {
            let c = frame.contacts.first
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .trackpadLive, object: nil,
                                                userInfo: c.map { ["x": $0.x, "y": $0.y] })
            }
        }
        let gestures = events.filter { if case .releaseClicks = $0 { return false } else { return true } }
        if !gestures.isEmpty {
            let device = frame.device
            DispatchQueue.main.async { [weak self] in
                for e in gestures { self?.perform(e, device: device) }
            }
        }
    }

    private func scheduleTick(after delay: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            let now = CACurrentMediaTime()
            self.lock.lock()
            var toPost: [CGEvent] = []
            for r in self.recognizers.values {
                for case let .releaseClicks(replay) in r.tick(time: now) { toPost += self.takeHeld(replay: replay) }
            }
            self.lock.unlock()
            self.post(toPost)
        }
    }

    // MARK: Akce (hlavní vlákno)

    private func perform(_ event: GestureEvent, device: Int) {
        let haptics = TrackpadPrefs.haptics
        switch event {
        case .slideBegan(let edge):
            Self.log("slide began: \(edge.rawValue) → \(functions[edge]?.rawValue ?? "?")")
            freezePointerIfWanted()
            notifyGesture(["edge": edge.rawValue, "active": true])
        case .step(let edge, let delta):
            guard let f = functions[edge], f.isLevel else { return }
            let fine = TrackpadPrefs.precise || NSEvent.modifierFlags.isSuperset(of: [.shift, .option])
            TrackpadActions.step(f, by: delta, fine: fine)
            TrackpadSensor.shared.tick(device: device, strength: haptics)
            notifyGesture(["edge": edge.rawValue, "active": true])
        case .slideEnded(let edge):
            Self.log("slide ended: \(edge.rawValue)")
            unfreezePointer()
            notifyGesture(["edge": edge.rawValue, "active": false])
        case .swipe(let edge, let dir):
            Self.log("swipe \(edge.rawValue) \(dir > 0 ? "next" : "previous")")
            TrackpadActions.swipe(dir)
            TrackpadSensor.shared.tick(device: device, strength: haptics == 0 ? 0 : min(3, haptics + 1))
            notifyGesture(["edge": edge.rawValue, "active": true])
        case .doubleTap(let target):
            TrackpadSensor.shared.tick(device: device, strength: haptics == 0 ? 0 : min(3, haptics + 1))
            switch target {
            case .corner(let corner):
                let action = actions[corner] ?? .none
                Self.log("double tap \(corner.rawValue) → \(action.rawValue)")
                notifyGesture(["corner": corner.rawValue])
                TrackpadActions.perform(action, corner: corner)
            case .bottomEdge:
                Self.log("double tap bottom edge → play/pause")
                notifyGesture(["edge": TrackpadEdge.bottom.rawValue, "active": false])
                TrackpadActions.playPause()
            }
        case .releaseClicks:
            break
        }
    }

    private func notifyGesture(_ info: [String: Any]) {
        guard liveObservers > 0 else { return }
        NotificationCenter.default.post(name: .trackpadGesture, object: nil, userInfo: info)
    }

    // MARK: Kurzor

    private func freezePointerIfWanted() {
        lock.lock()
        let want = holdPointer && tapPort != nil && !pointerFrozen
        let start = touchStartCursor
        if want { pointerFrozen = true; frozenAt = start }
        lock.unlock()
        guard want else { return }
        // Než se tah rozpoznal, kurzor ujel pár milimetrů — vrátit ho, kde byl při dotyku.
        if let start { CGWarpMouseCursorPosition(start) }
        CGAssociateMouseAndMouseCursorPosition(0)
        watchFrozenPointer()
    }

    private func unfreezePointer() {
        lock.lock()
        let was = pointerFrozen
        let at = frozenAt
        pointerFrozen = false
        frozenAt = nil
        lock.unlock()
        guard was else { return }
        if let at { CGWarpMouseCursorPosition(at) }
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    /// Pojistka: když snímky přestanou chodit (odpojený trackpad, spánek), kurzor se uvolní.
    private func watchFrozenPointer() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let frozen = self.pointerFrozen
            let stale = CACurrentMediaTime() - self.lastFrameTime > 0.4
            self.lock.unlock()
            guard frozen else { return }
            if stale {
                Self.log("pointer watchdog: no frames, releasing")
                self.unfreezePointer()
            } else {
                self.watchFrozenPointer()
            }
        }
    }

    // MARK: Event tap

    private func updateTap() {
        let trusted = AXIsProcessTrusted()
        lock.lock()
        let needsClicks = !baseConfig.corners.isEmpty || baseConfig.bottomDoubleTap
        let needsPointer = holdPointer
        lock.unlock()
        let want = running && trusted && (needsClicks || needsPointer)
        if want == (tapPort != nil) { return }
        if want { installTap() } else { removeTap() }
    }

    private func installTap() {
        var mask: CGEventMask = 0
        for t in [CGEventType.leftMouseDown, .leftMouseUp, .mouseMoved] { mask |= 1 << CGEventMask(t.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, _ in
            TrackpadController.shared.tapEvent(type, event)
        }
        guard let port = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                                           eventsOfInterest: mask, callback: callback, userInfo: nil)
                ?? CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                     eventsOfInterest: mask, callback: callback, userInfo: nil)
        else {
            Self.log("event tap: create failed")
            return
        }
        tapPort = port
        lock.lock()
        tapActive = true
        applyConfigLocked()
        lock.unlock()
        let source = CFMachPortCreateRunLoopSource(nil, port, 0)
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            let rl = CFRunLoopGetCurrent()
            self?.tapRunLoop = rl
            CFRunLoopAddSource(rl, source, .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "NotchOverlay.trackpad.tap"
        thread.qualityOfService = .userInteractive
        thread.start()
        _ = ready.wait(timeout: .now() + 1)
        Self.log("event tap: installed")
    }

    private func removeTap() {
        guard let port = tapPort else { return }
        CGEvent.tapEnable(tap: port, enable: false)
        CFMachPortInvalidate(port)
        if let rl = tapRunLoop { CFRunLoopStop(rl) }
        tapPort = nil
        tapRunLoop = nil
        lock.lock()
        tapActive = false
        applyConfigLocked()
        let toPost = takeHeld(replay: true)
        let unfreeze = pointerFrozen
        lock.unlock()
        post(toPost)
        if unfreeze { unfreezePointer() }
        Self.log("event tap: removed")
    }

    /// Vlákno tapu: musí být rychlé, jinak systém tap vypne (pak se zapne znovu).
    fileprivate func tapEvent(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tapPort { CGEvent.tapEnable(tap: tapPort, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        if event.getIntegerValueField(.eventSourceUserData) == Self.replayMarker {
            return Unmanaged.passUnretained(event)
        }
        let now = CACurrentMediaTime()
        lock.lock()
        defer { lock.unlock() }
        switch type {
        case .mouseMoved:
            return pointerFrozen ? nil : Unmanaged.passUnretained(event)
        case .leftMouseDown, .leftMouseUp:
            if type == .leftMouseDown { for r in recognizers.values { r.mouseDown(time: now) } }
            if recognizers.values.contains(where: { now < $0.discardClicksUntil }) {
                if Self.debug { Self.log("click discarded (double tap)") }
                return nil
            }
            if recognizers.values.contains(where: { $0.clicksOnHold }) || (type == .leftMouseUp && !held.isEmpty),
               let copy = event.copy() {
                if held.isEmpty {
                    heldSince = now
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.85) { [weak self] in self?.flushStaleHeld() }
                }
                held.append(copy)
                return nil
            }
            return Unmanaged.passUnretained(event)
        default:
            return Unmanaged.passUnretained(event)
        }
    }

    /// Volat pod zámkem; vrací události k odeslání (posílat až po odemčení).
    private func takeHeld(replay: Bool) -> [CGEvent] {
        guard !held.isEmpty else { return [] }
        let events = held
        held = []
        if Self.debug { Self.log("clicks \(replay ? "replayed" : "dropped"): \(events.count)") }
        return replay ? events : []
    }

    private func post(_ events: [CGEvent]) {
        for e in events {
            e.setIntegerValueField(.eventSourceUserData, value: Self.replayMarker)
            e.post(tap: .cghidEventTap)
        }
    }

    private func flushStaleHeld() {
        lock.lock()
        let stale = !held.isEmpty && CACurrentMediaTime() - heldSince > 0.8
        let toPost = stale ? takeHeld(replay: true) : []
        lock.unlock()
        post(toPost)
    }

    // MARK: Log

    /// Ladicí log do ~/.claude/vibe-trackpad-debug.txt — jen s `defaults write com.matejkrcek.notchoverlay trackpadDebug -bool true`.
    static func log(_ msg: String) {
        guard debug else { return }
        let line = "\(Date()) \(msg)\n"
        logQueue.async {
            let url = URL(fileURLWithPath: NSString(string: "~/.claude/vibe-trackpad-debug.txt").expandingTildeInPath)
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile()
                h.write(Data(line.utf8))
                try? h.close()
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
    }
}
