import AppKit
import AudioToolbox
import CoreAudio

/// Co dělá tah po hraně.
enum EdgeFunction: String, CaseIterable {
    case off, volume, brightness, keyLight, tracks

    var title: String {
        switch self {
        case .off: return "None"
        case .volume: return "Volume"
        case .brightness: return "Brightness"
        case .keyLight: return "Keyboard light"
        case .tracks: return "Skip tracks"
        }
    }
    var symbol: String {
        switch self {
        case .off: return "minus"
        case .volume: return "speaker.wave.2.fill"
        case .brightness: return "sun.max.fill"
        case .keyLight: return "keyboard"
        case .tracks: return "forward.end.fill"
        }
    }
    var isLevel: Bool { self == .volume || self == .brightness || self == .keyLight }
}

/// Co udělá dvojité ťuknutí do rohu.
enum CornerAction: String, CaseIterable {
    case none, missionControl, appWindows, showDesktop, apps, lockScreen, sleepDisplay,
         mute, playPause, nextTrack, previousTrack, screenshot, spotlight, openApp

    var title: String {
        switch self {
        case .none: return "None"
        case .missionControl: return "Mission Control"
        case .appWindows: return "App windows"
        case .showDesktop: return "Show desktop"
        case .apps: return "Apps"
        case .lockScreen: return "Lock screen"
        case .sleepDisplay: return "Sleep display"
        case .mute: return "Mute"
        case .playPause: return "Play / Pause"
        case .nextTrack: return "Next track"
        case .previousTrack: return "Previous track"
        case .screenshot: return "Screenshot"
        case .spotlight: return "Spotlight"
        case .openApp: return "Open an app…"
        }
    }
    var symbol: String {
        switch self {
        case .none: return "plus"
        case .missionControl: return "rectangle.3.offgrid.fill"
        case .appWindows: return "macwindow.on.rectangle"
        case .showDesktop: return "menubar.dock.rectangle"
        case .apps: return "square.grid.3x3.fill"
        case .lockScreen: return "lock.fill"
        case .sleepDisplay: return "moon.fill"
        case .mute: return "speaker.slash.fill"
        case .playPause: return "playpause.fill"
        case .nextTrack: return "forward.end.fill"
        case .previousTrack: return "backward.end.fill"
        case .screenshot: return "camera.viewfinder"
        case .spotlight: return "magnifyingglass"
        case .openApp: return "app.badge"
        }
    }
    /// Skupiny v menu (oddělovač za každou).
    static let menuGroups: [[CornerAction]] = [
        [.none],
        [.missionControl, .appWindows, .showDesktop, .apps, .spotlight],
        [.mute, .playPause, .nextTrack, .previousTrack],
        [.lockScreen, .sleepDisplay, .screenshot],
        [.openApp],
    ]
}

/// Nastavení gest trackpadu (UserDefaults). Celé je ve výchozím stavu vypnuté.
enum TrackpadPrefs {
    private static var d: UserDefaults { .standard }

    static var enabled: Bool {
        get { d.bool(forKey: "trackpadEnabled") }
        set { d.set(newValue, forKey: "trackpadEnabled") }
    }

    static func edge(_ e: TrackpadEdge) -> EdgeFunction {
        if let raw = d.string(forKey: "trackpadEdge." + e.rawValue), let f = EdgeFunction(rawValue: raw) { return f }
        switch e {
        case .left: return .brightness
        case .right: return .volume
        case .top: return .keyLight
        case .bottom: return .tracks
        }
    }
    static func setEdge(_ e: TrackpadEdge, _ f: EdgeFunction) {
        d.set(f.rawValue, forKey: "trackpadEdge." + e.rawValue)
    }

    static func corner(_ c: TrackpadCorner) -> CornerAction {
        if let raw = d.string(forKey: "trackpadCorner." + c.rawValue), let a = CornerAction(rawValue: raw) { return a }
        switch c {
        case .topLeft: return .missionControl
        case .topRight: return .mute
        case .bottomLeft: return .lockScreen
        case .bottomRight: return .none
        }
    }
    static func setCorner(_ c: TrackpadCorner, _ a: CornerAction) {
        d.set(a.rawValue, forKey: "trackpadCorner." + c.rawValue)
    }
    /// Appka pro „Open an app…" v daném rohu.
    static func cornerApp(_ c: TrackpadCorner) -> String? {
        d.string(forKey: "trackpadCornerApp." + c.rawValue)
    }
    static func setCornerApp(_ c: TrackpadCorner, _ path: String?) {
        d.set(path, forKey: "trackpadCornerApp." + c.rawValue)
    }

    /// 0 vypnuto, 1 slabé, 2 střední, 3 silné.
    static var haptics: Int {
        get { d.object(forKey: "trackpadHaptics") as? Int ?? 2 }
        set { d.set(newValue, forKey: "trackpadHaptics") }
    }
    /// Násobek citlivosti: víc = kratší tah na krok.
    static var sensitivity: Double {
        get { d.object(forKey: "trackpadSensitivity") as? Double ?? 1 }
        set { d.set(newValue, forKey: "trackpadSensitivity") }
    }
    /// Šířka pruhu u hrany v mm.
    static var edgeWidth: Double {
        get { d.object(forKey: "trackpadEdgeWidth") as? Double ?? 9 }
        set { d.set(newValue, forKey: "trackpadEdgeWidth") }
    }
    /// Každý krok jen čtvrtinový (jako ⇧⌥ s klávesou hlasitosti).
    static var precise: Bool {
        get { d.bool(forKey: "trackpadPrecise") }
        set { d.set(newValue, forKey: "trackpadPrecise") }
    }
    /// Levá/pravá hrana: tah smí začít jen ve spodní části (1, 0.75, 0.5, 0.25).
    static var activeArea: Double {
        get { d.object(forKey: "trackpadActiveArea") as? Double ?? 1 }
        set { d.set(newValue, forKey: "trackpadActiveArea") }
    }
    /// "none" / "fn" / "option": tah po hraně jen při držené klávese.
    static var requireKey: String {
        get { d.string(forKey: "trackpadRequireKey") ?? "none" }
        set { d.set(newValue, forKey: "trackpadRequireKey") }
    }
    static var holdPointer: Bool {
        get { d.object(forKey: "trackpadHoldPointer") as? Bool ?? true }
        set { d.set(newValue, forKey: "trackpadHoldPointer") }
    }
    static var bottomDoubleTap: Bool {
        get { d.bool(forKey: "trackpadBottomDoubleTap") }
        set { d.set(newValue, forKey: "trackpadBottomDoubleTap") }
    }
}

/// Provádí akce. Se zpřístupněním (Accessibility) jdou hlasitost, jas a média přes
/// systémové mediální klávesy — macOS ukáže svůj ukazatel a ⇧⌥ dělá čtvrtinové kroky.
/// Bez něj se hlasitost a jas nastaví napřímo (bez systémového ukazatele) a média nejdou.
enum TrackpadActions {
    // NX_KEYTYPE_* z IOKit/hidsystem/ev_keymap.h
    private static let soundUp: Int32 = 0, soundDown: Int32 = 1
    private static let brightnessUp: Int32 = 2, brightnessDown: Int32 = 3
    private static let muteKey: Int32 = 7
    private static let play: Int32 = 16, next: Int32 = 17, previous: Int32 = 18

    /// Zpřístupnění se ověřuje nejvýš jednou za 2 s — tah posílá až desítky kroků za sekundu.
    private static var trustCheck: (value: Bool, at: Double) = (false, -10)
    static var canPostKeys: Bool {
        let now = CACurrentMediaTime()
        if now - trustCheck.at > 2 { trustCheck = (AXIsProcessTrusted(), now) }
        return trustCheck.value
    }

    // MARK: Úrovně

    static func step(_ function: EdgeFunction, by delta: Int, fine: Bool) {
        switch function {
        case .volume:
            if canPostKeys {
                postMediaKey(delta > 0 ? soundUp : soundDown, fine: fine)
            } else {
                Levels.setVolume(Levels.volume + Float(delta) / (fine ? 64 : 16))
            }
        case .brightness:
            if canPostKeys {
                postMediaKey(delta > 0 ? brightnessUp : brightnessDown, fine: fine)
            } else {
                Levels.stepBrightness(by: Float(delta) / (fine ? 64 : 16))
            }
        case .keyLight:
            if let k = Levels.keyLight {
                Levels.setKeyLight(k + Float(delta) / (fine ? 64 : 16))
            }
        case .tracks, .off:
            break
        }
    }

    static func swipe(_ direction: Int) {
        if canPostKeys { postMediaKey(direction > 0 ? next : previous) }
    }

    static func playPause() {
        if canPostKeys { postMediaKey(play) }
    }

    static func perform(_ action: CornerAction, corner: TrackpadCorner) {
        switch action {
        case .none: break
        case .missionControl: openApp("/System/Applications/Mission Control.app")
        case .appWindows: dock("com.apple.expose.front.awake")
        case .showDesktop: dock("com.apple.showdesktop.awake")
        case .apps:
            if FileManager.default.fileExists(atPath: "/System/Applications/Apps.app") {
                openApp("/System/Applications/Apps.app")
            } else {
                dock("com.apple.launchpad.toggle")
            }
        case .lockScreen: lockScreen()
        case .sleepDisplay: run("/usr/bin/pmset", ["displaysleepnow"])
        case .mute:
            if canPostKeys { postMediaKey(muteKey) } else { Levels.toggleMute() }
        case .playPause: playPause()
        case .nextTrack: swipe(1)
        case .previousTrack: swipe(-1)
        case .screenshot: openApp("/System/Applications/Utilities/Screenshot.app")
        case .spotlight: postKey(49, flags: .maskCommand)   // ⌘Space
        case .openApp:
            if let path = TrackpadPrefs.cornerApp(corner) { openApp(path) }
        }
    }

    // MARK: Systém

    /// Mediální klávesa jako ze skutečné klávesnice (NSSystemDefined, subtype 8).
    private static func postMediaKey(_ key: Int32, fine: Bool = false) {
        let mods: UInt = fine ? (NSEvent.ModifierFlags.shift.rawValue | NSEvent.ModifierFlags.option.rawValue) : 0
        for down in [true, false] {
            let state: Int32 = down ? 0xA : 0xB
            let ev = NSEvent.otherEvent(with: .systemDefined, location: .zero,
                                        modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state) << 8 | mods),
                                        timestamp: 0, windowNumber: 0, context: nil, subtype: 8,
                                        data1: Int((key << 16) | (state << 8)), data2: -1)
            ev?.cgEvent?.post(tap: .cghidEventTap)
        }
    }

    private static func postKey(_ code: CGKeyCode, flags: CGEventFlags) {
        guard canPostKeys else { return }
        let src = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            let ev = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down)
            ev?.flags = flags
            ev?.post(tap: .cghidEventTap)
        }
    }

    private static func openApp(_ path: String) {
        let url = URL(fileURLWithPath: path)
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, error in
            if let error { TrackpadController.log("open \(path): \(error.localizedDescription)") }
        }
    }

    private static func run(_ exe: String, _ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        try? p.run()
    }

    private typealias DockNotify = @convention(c) (CFString, Int32) -> Void
    private static let dockNotify: DockNotify? = {
        let h = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_NOW)
        return dlsym(h, "CoreDockSendNotification").map { unsafeBitCast($0, to: DockNotify.self) }
    }()

    private static func dock(_ name: String) {
        dockNotify?(name as CFString, 0)
    }

    private typealias LockFn = @convention(c) () -> Void
    private static let lockFn: LockFn? = {
        let h = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_NOW)
        return dlsym(h, "SACLockScreenImmediate").map { unsafeBitCast($0, to: LockFn.self) }
    }()

    private static func lockScreen() {
        if let lockFn { lockFn() } else { postKey(12, flags: [.maskCommand, .maskControl]) }   // ⌃⌘Q
    }
}

/// Aktuální úrovně pro živou mapu v nastavení a pro přímé nastavení bez zpřístupnění.
enum Levels {
    // MARK: Hlasitost (CoreAudio, výchozí výstup)

    private static func outputDevice() -> AudioObjectID? {
        var id = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        let r = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
        return r == noErr && id != 0 ? id : nil
    }

    private static func volumeAddress() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                                   mScope: kAudioDevicePropertyScopeOutput,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    /// 0…1; −1 když výstup hlasitost nemá (např. HDMI).
    static var volume: Float {
        guard let dev = outputDevice() else { return -1 }
        var v: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        var addr = volumeAddress()
        return AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &v) == noErr ? v : -1
    }

    static func setVolume(_ value: Float) {
        guard let dev = outputDevice() else { return }
        var v = Float32(min(max(value, 0), 1))
        var addr = volumeAddress()
        AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &v)
        if v > 0, muted { toggleMute() }
    }

    private static func muteAddress() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute,
                                   mScope: kAudioDevicePropertyScopeOutput,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    static var muted: Bool {
        guard let dev = outputDevice() else { return false }
        var m: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = muteAddress()
        return AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &m) == noErr && m != 0
    }

    static func toggleMute() {
        guard let dev = outputDevice() else { return }
        var m: UInt32 = muted ? 0 : 1
        var addr = muteAddress()
        AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &m)
    }

    // MARK: Jas vestavěného displeje (DisplayServices)

    private typealias GetB = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetB = @convention(c) (UInt32, Float) -> Int32
    private static let displayServices = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW)
    private static let getB: GetB? = dlsym(displayServices, "DisplayServicesGetBrightness").map { unsafeBitCast($0, to: GetB.self) }
    private static let setB: SetB? = dlsym(displayServices, "DisplayServicesSetBrightness").map { unsafeBitCast($0, to: SetB.self) }

    private static var builtInDisplay: CGDirectDisplayID? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return nil }
        return ids.prefix(Int(count)).first { CGDisplayIsBuiltin($0) != 0 }
    }

    /// 0…1, nil bez vestavěného displeje (zavřené víko).
    static var brightness: Float? {
        guard let getB, let id = builtInDisplay else { return nil }
        var b: Float = 0
        return getB(id, &b) == 0 ? b : nil
    }

    static func setBrightness(_ value: Float) {
        guard let setB, let id = builtInDisplay else { return }
        _ = setB(id, min(max(value, 0), 1))
    }

    // Plynulý krok jasu (cesta bez Zpřístupnění). DisplayServices mění jas okamžitě, takže
    // tah po hraně by skákal po 6 % a blikalo by to. Kroky se proto sčítají do cíle a jas
    // k němu dojede za zhruba 0,15 s (60 snímků za sekundu), jako po klávese jasu.
    private static var brightnessTarget: Float?
    private static var brightnessShown: Float = 0
    private static var fadeTimer: Timer?

    /// Jen z hlavního vlákna.
    static func stepBrightness(by delta: Float) {
        guard let current = brightness else { return }
        if fadeTimer == nil { brightnessShown = current }
        brightnessTarget = min(max((brightnessTarget ?? current) + delta, 0), 1)
        guard fadeTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { t in
            guard let target = brightnessTarget else {
                t.invalidate()
                fadeTimer = nil
                return
            }
            let diff = target - brightnessShown
            if abs(diff) < 0.002 {
                setBrightness(target)
                t.invalidate()
                fadeTimer = nil
                brightnessTarget = nil   // další tah začne od skutečné hodnoty
                return
            }
            brightnessShown += diff * 0.28
            setBrightness(brightnessShown)
        }
        RunLoop.main.add(timer, forMode: .common)
        fadeTimer = timer
        timer.fire()
    }

    // MARK: Podsvícení klávesnice (CoreBrightness)

    private typealias GetK = @convention(c) (AnyObject, Selector, UInt64) -> Float
    private typealias BoolK = @convention(c) (AnyObject, Selector, UInt64) -> Bool
    private typealias SetK = @convention(c) (AnyObject, Selector, Float, Int32, Bool, UInt64) -> Bool

    private static let keyboard: (client: NSObject, id: UInt64)? = {
        guard dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_NOW) != nil,
              let cls = NSClassFromString("KeyboardBrightnessClient") as? NSObject.Type else { return nil }
        let client = cls.init()
        let idsSel = NSSelectorFromString("copyKeyboardBacklightIDs")
        guard client.responds(to: idsSel),
              let ids = client.perform(idsSel)?.takeRetainedValue() as? [NSNumber],
              let id = ids.first?.uint64Value else { return nil }
        return (client, id)
    }()

    static var keyLight: Float? {
        guard let kb = keyboard else { return nil }
        let sel = NSSelectorFromString("brightnessForKeyboard:")
        guard kb.client.responds(to: sel) else { return nil }
        return unsafeBitCast(kb.client.method(for: sel), to: GetK.self)(kb.client, sel, kb.id)
    }

    /// Ve světlé místnosti macOS podsvícení drží vypnuté (okolní světlo ho „přebije").
    static var keyLightSuppressedByDaylight: Bool {
        guard let kb = keyboard else { return false }
        let sel = NSSelectorFromString("isBacklightSaturatedOnKeyboard:")
        guard kb.client.responds(to: sel) else { return false }
        return unsafeBitCast(kb.client.method(for: sel), to: BoolK.self)(kb.client, sel, kb.id)
    }

    static func setKeyLight(_ value: Float) {
        guard let kb = keyboard else { return }
        let sel = NSSelectorFromString("setBrightness:fadeSpeed:commit:forKeyboard:")
        guard kb.client.responds(to: sel) else { return }
        _ = unsafeBitCast(kb.client.method(for: sel), to: SetK.self)(kb.client, sel, min(max(value, 0), 1), 80, true, kb.id)
    }
}
