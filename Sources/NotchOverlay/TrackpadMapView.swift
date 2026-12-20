import AppKit
import UniformTypeIdentifiers

/// Živá mapa trackpadu v nastavení. Hrany ukazují, co ovládají, a aktuální úroveň
/// (hlasitost, jas, podsvícení klávesnice), spodní hrana s přeskakováním skladeb ukazuje
/// ovládání přehrávání. Rohy nesou akci dvojitého ťuknutí. Klik na hranu nebo roh otevře
/// nabídku. Prst na trackpadu se kreslí jako svítící tečka.
///
/// Úrovně se čtou dvakrát za sekundu jen, když je mapa v otevřeném okně.
final class TrackpadMapView: NSView {
    var onChange: (() -> Void)?

    enum Zone: Equatable {
        case edge(TrackpadEdge)
        case corner(TrackpadCorner)
    }

    private var volume: Float = -1
    private var muted = false
    private var brightness: Float?
    private var keyLight: Float?
    private var finger: CGPoint?
    private var activeEdge: TrackpadEdge?
    private var flash: (corner: TrackpadCorner, at: Date)?
    private var hoverZone: Zone? {
        didSet { if hoverZone != oldValue { needsDisplay = true } }
    }
    /// Myš nad mapou: jen tehdy se ukážou nepoužité hrany a rohy (čárkovaně s plusem),
    /// jinak mapa ukazuje jen to, co je zapnuté.
    private var pointerInside = false {
        didSet { if pointerInside != oldValue { needsDisplay = true } }
    }
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var live = false

    private let pad: CGFloat = 14
    private let chip: CGFloat = 46
    private let gap: CGFloat = 8

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame: NSRect) {
        super.init(frame: frame)
        readLevels()
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self))
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: Živá data

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { startLive() } else { stopLive() }
    }

    private func startLive() {
        guard !live, let window else { return }
        live = true
        TrackpadController.shared.addLiveObserver()
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .trackpadLive, object: nil, queue: .main) { [weak self] n in
            guard let self else { return }
            if let x = n.userInfo?["x"] as? Double, let y = n.userInfo?["y"] as? Double {
                self.finger = CGPoint(x: x, y: y)
            } else {
                self.finger = nil
            }
            self.needsDisplay = true
        })
        observers.append(nc.addObserver(forName: .trackpadGesture, object: nil, queue: .main) { [weak self] n in
            guard let self else { return }
            if let e = (n.userInfo?["edge"] as? String).flatMap(TrackpadEdge.init(rawValue:)) {
                self.activeEdge = (n.userInfo?["active"] as? Bool ?? false) ? e : nil
            }
            if let c = (n.userInfo?["corner"] as? String).flatMap(TrackpadCorner.init(rawValue:)) {
                self.flash = (c, Date())
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in self?.needsDisplay = true }
            }
            // systém klávesu zpracuje s malým zpožděním
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in self?.readLevels() }
            self.needsDisplay = true
        })
        observers.append(nc.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            self?.stopLive()
        })
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.readLevels() }
        t.tolerance = 0.2
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func stopLive() {
        guard live else { return }
        live = false
        TrackpadController.shared.removeLiveObserver()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        timer?.invalidate()
        timer = nil
        finger = nil
        activeEdge = nil
    }

    private func readLevels() {
        let v = Levels.volume, m = Levels.muted, b = Levels.brightness, k = Levels.keyLight
        guard v != volume || m != muted || b != brightness || k != keyLight else { return }
        volume = v
        muted = m
        brightness = b
        keyLight = k
        needsDisplay = true
    }

    private func level(_ f: EdgeFunction) -> Float? {
        switch f {
        case .volume: return volume >= 0 ? (muted ? 0 : volume) : nil
        case .brightness: return brightness
        case .keyLight: return keyLight
        default: return nil
        }
    }

    // MARK: Rozvržení

    private var surfaceRect: NSRect { bounds.insetBy(dx: 1, dy: 1) }

    private func rect(for zone: Zone) -> NSRect {
        let s = surfaceRect
        let side = pad + chip + gap
        switch zone {
        case .corner(.topLeft): return NSRect(x: s.minX + pad, y: s.minY + pad, width: chip, height: chip)
        case .corner(.topRight): return NSRect(x: s.maxX - pad - chip, y: s.minY + pad, width: chip, height: chip)
        case .corner(.bottomLeft): return NSRect(x: s.minX + pad, y: s.maxY - pad - chip, width: chip, height: chip)
        case .corner(.bottomRight): return NSRect(x: s.maxX - pad - chip, y: s.maxY - pad - chip, width: chip, height: chip)
        case .edge(.left): return NSRect(x: s.minX + pad, y: s.minY + side, width: chip, height: s.height - 2 * side)
        case .edge(.right): return NSRect(x: s.maxX - pad - chip, y: s.minY + side, width: chip, height: s.height - 2 * side)
        case .edge(.top): return NSRect(x: s.minX + side, y: s.minY + pad, width: s.width - 2 * side, height: chip)
        case .edge(.bottom): return NSRect(x: s.minX + side, y: s.maxY - pad - chip, width: s.width - 2 * side, height: chip)
        }
    }

    private func zone(at p: NSPoint) -> Zone? {
        for c in TrackpadCorner.allCases where rect(for: .corner(c)).insetBy(dx: -4, dy: -4).contains(p) { return .corner(c) }
        for e in TrackpadEdge.allCases where rect(for: .edge(e)).insetBy(dx: -3, dy: -3).contains(p) { return .edge(e) }
        return nil
    }

    // MARK: Kreslení

    private var dark: Bool { effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }

    /// Barvy výplně (spodní, horní) podle funkce hrany.
    private static func palette(_ f: EdgeFunction) -> (bottom: NSColor, top: NSColor) {
        func c(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: 1) }
        switch f {
        case .volume: return (c(0.27, 0.70, 0.63), c(0.66, 0.94, 0.88))
        case .brightness: return (c(0.96, 0.61, 0.22), c(1.0, 0.87, 0.53))
        case .keyLight: return (c(0.51, 0.44, 0.94), c(0.82, 0.78, 1.0))
        case .tracks: return (c(0.93, 0.42, 0.58), c(1.0, 0.76, 0.83))
        case .off: return (.systemGray, .systemGray)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let enabled = TrackpadPrefs.enabled
        let s = surfaceRect
        let surface = NSBezierPath(roundedRect: s, xRadius: 26, yRadius: 26)
        (dark ? NSColor.white.withAlphaComponent(0.045) : NSColor.white.withAlphaComponent(0.75)).setFill()
        surface.fill()
        NSGraphicsContext.saveGraphicsState()
        surface.addClip()
        NSGradient(colors: [NSColor.white.withAlphaComponent(dark ? 0.06 : 0.4), NSColor.white.withAlphaComponent(0)])?
            .draw(from: NSPoint(x: s.midX, y: s.minY), to: NSPoint(x: s.midX, y: s.minY + s.height * 0.55), options: [])
        NSGraphicsContext.restoreGraphicsState()
        (dark ? NSColor.white.withAlphaComponent(0.1) : NSColor.black.withAlphaComponent(0.07)).setStroke()
        surface.lineWidth = 1
        surface.stroke()

        let ctx = NSGraphicsContext.current?.cgContext
        ctx?.saveGState()
        if !enabled { ctx?.setAlpha(0.55) }
        for e in TrackpadEdge.allCases where pointerInside || TrackpadPrefs.edge(e) != .off { drawEdge(e) }
        for c in TrackpadCorner.allCases where pointerInside || TrackpadPrefs.corner(c) != .none { drawCorner(c) }
        ctx?.restoreGState()

        drawCenter(enabled: enabled)
        if enabled, let finger { drawFinger(finger) }
    }

    private func drawEdge(_ e: TrackpadEdge) {
        let r = rect(for: .edge(e))
        guard r.width > 10, r.height > 10 else { return }
        let fn = TrackpadPrefs.edge(e)
        let radius = min(r.width, r.height) / 2
        let path = NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius)
        let pal = Self.palette(fn)
        let highlighted = activeEdge == e || hoverZone == .edge(e)
        let secondary = NSColor.secondaryLabelColor
        let onFill = NSColor.black.withAlphaComponent(0.72)

        if fn == .off {
            // nepoužitá hrana: čárkovaný obrys a plus — klik ji zase přidá
            path.lineWidth = 1.2
            path.setLineDash([4, 4], count: 2, phase: 0)
            (highlighted ? NSColor.secondaryLabelColor : NSColor.tertiaryLabelColor).setStroke()
            path.stroke()
            drawSymbol("plus", center: NSPoint(x: r.midX, y: r.midY), size: 14,
                       color: highlighted ? .secondaryLabelColor : .tertiaryLabelColor)
        } else {
            (dark ? NSColor.white.withAlphaComponent(0.07) : NSColor.black.withAlphaComponent(0.045)).setFill()
            path.fill()
            let lvl = level(fn)
            var fill = NSRect.zero
            if let lvl, lvl > 0 {
                // aspoň celá kapsle na konci dráhy — ikona pak vždy leží na barvě
                let f = CGFloat(min(max(lvl, 0), 1))
                let fh = max(r.width, r.height * f), fw = max(r.height, r.width * f)
                fill = e.isVertical
                    ? NSRect(x: r.minX, y: r.maxY - fh, width: r.width, height: fh)
                    : NSRect(x: r.minX, y: r.minY, width: fw, height: r.height)
                // přechod přes celou dráhu, oříznutý na tvar dráhy a na výšku úrovně
                NSGraphicsContext.saveGraphicsState()
                path.addClip()
                NSBezierPath(rect: fill).addClip()
                let g = NSGradient(starting: pal.bottom, ending: pal.top)
                if e.isVertical {
                    g?.draw(from: NSPoint(x: r.midX, y: r.maxY), to: NSPoint(x: r.midX, y: r.minY), options: [])
                } else {
                    g?.draw(from: NSPoint(x: r.minX, y: r.midY), to: NSPoint(x: r.maxX, y: r.midY), options: [])
                }
                NSGraphicsContext.restoreGraphicsState()
            }

            let symbol = fn == .volume && muted ? "speaker.slash.fill" : fn.symbol
            if fn == .tracks {
                if e.isVertical {
                    drawSymbol("forward.end.fill", center: NSPoint(x: r.midX, y: r.minY + 22), size: 13, color: secondary)
                    drawSymbol("playpause.fill", center: NSPoint(x: r.midX, y: r.midY), size: 13, color: secondary)
                    drawSymbol("backward.end.fill", center: NSPoint(x: r.midX, y: r.maxY - 22), size: 13, color: secondary)
                } else {
                    for (i, name) in ["backward.end.fill", "playpause.fill", "forward.end.fill"].enumerated() {
                        drawSymbol(name, center: NSPoint(x: r.midX + CGFloat(i - 1) * 40, y: r.midY), size: 14, color: secondary)
                    }
                }
            } else if e.isVertical {
                let value = lvl.map { "\(Int(($0 * 100).rounded()))" } ?? "–"
                let topCovered = fill.height > r.height - 30
                drawText(value, center: NSPoint(x: r.midX, y: r.minY + 21),
                         font: NSFont.monospacedDigitSystemFont(ofSize: 14, weight: .semibold).rounded,
                         color: topCovered ? onFill : .labelColor)
                let bottomCovered = fill.height > 30
                drawSymbol(symbol, center: NSPoint(x: r.midX, y: r.maxY - 22), size: 16,
                           color: bottomCovered ? .white : secondary)
            } else {
                let iconCovered = fill.width > 36
                drawSymbol(symbol, center: NSPoint(x: r.minX + 26, y: r.midY), size: 15,
                           color: iconCovered ? .white : secondary)
                let title = fn.title
                let font = NSFont.systemFont(ofSize: 13, weight: .medium)
                let tw = (title as NSString).size(withAttributes: [.font: font]).width
                let titleCovered = fill.maxX > r.minX + 54 + tw / 2
                drawText(title, origin: NSPoint(x: r.minX + 54, y: r.midY), font: font,
                         color: titleCovered ? onFill : .labelColor)
                let value = lvl.map { "\(Int(($0 * 100).rounded()))" } ?? "–"
                let valueCovered = fill.maxX > r.maxX - 30
                drawText(value, center: NSPoint(x: r.maxX - 26, y: r.midY),
                         font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold).rounded,
                         color: valueCovered ? onFill : .secondaryLabelColor)
            }
        }

        if highlighted {
            let ring = NSBezierPath(roundedRect: r.insetBy(dx: -1.5, dy: -1.5), xRadius: radius + 1.5, yRadius: radius + 1.5)
            ring.lineWidth = 2
            (fn == .off ? NSColor.controlAccentColor : pal.bottom).withAlphaComponent(activeEdge == e ? 1 : 0.7).setStroke()
            ring.stroke()
        }
    }

    private func drawCorner(_ c: TrackpadCorner) {
        let r = rect(for: .corner(c))
        let action = TrackpadPrefs.corner(c)
        let path = NSBezierPath(ovalIn: r)
        let hovered = hoverZone == .corner(c)
        let flashing = flash.map { $0.corner == c && Date().timeIntervalSince($0.at) < 0.5 } ?? false
        let fill: NSColor
        if flashing {
            fill = NSColor.controlAccentColor.withAlphaComponent(0.85)
        } else if hovered {
            fill = dark ? NSColor.white.withAlphaComponent(0.14) : NSColor.black.withAlphaComponent(0.09)
        } else {
            fill = dark ? NSColor.white.withAlphaComponent(0.08) : NSColor.black.withAlphaComponent(0.05)
        }
        fill.setFill()
        path.fill()
        (dark ? NSColor.white.withAlphaComponent(0.1) : NSColor.black.withAlphaComponent(0.06)).setStroke()
        path.lineWidth = 1
        path.stroke()

        if action == .openApp, let app = TrackpadPrefs.cornerApp(c) {
            let icon = NSWorkspace.shared.icon(forFile: app)
            icon.draw(in: r.insetBy(dx: 10, dy: 10), from: .zero, operation: .sourceOver, fraction: 1,
                      respectFlipped: true, hints: nil)
        } else {
            drawSymbol(action.symbol, center: NSPoint(x: r.midX, y: r.midY), size: action == .none ? 13 : 15,
                       color: flashing ? .white : action == .none ? .tertiaryLabelColor : .labelColor)
        }
    }

    private func drawCenter(enabled: Bool) {
        let side = pad + chip + gap + 8
        let inner = surfaceRect.insetBy(dx: side, dy: side)
        let c = NSPoint(x: inner.midX, y: inner.midY)
        let title: String, sub: String
        if let zone = hoverZone {
            switch zone {
            case .edge(let e):
                title = "\(Self.name(e)) edge"
                sub = TrackpadPrefs.edge(e) == .off ? "Not used. Click to add a control"
                    : TrackpadPrefs.edge(e) == .tracks ? "Swipe along it to skip tracks"
                    : "Slide along it: \(TrackpadPrefs.edge(e).title.lowercased())"
            case .corner(let k):
                title = "\(Self.name(k)) corner"
                let a = TrackpadPrefs.corner(k)
                sub = a == .none ? "Not used. Click to add an action"
                    : !TrackpadActions.canPostKeys ? "Double-tap works after you allow Accessibility"
                    : a == .openApp ? "Double-tap: open \(Self.appName(TrackpadPrefs.cornerApp(k)) ?? "an app")"
                    : "Double-tap: \(a.title)"
            }
        } else if !enabled {
            title = "Gestures are off"
            sub = "Turn them on below"
        } else {
            let edges = TrackpadEdge.allCases.contains { TrackpadPrefs.edge($0) != .off }
            let corners = TrackpadCorner.allCases.contains { TrackpadPrefs.corner($0) != .none }
            let unused = !edges || !corners || TrackpadEdge.allCases.contains { TrackpadPrefs.edge($0) == .off }
                || TrackpadCorner.allCases.contains { TrackpadPrefs.corner($0) == .none }
            title = edges ? "Slide an edge" : corners ? "Double-tap a corner" : "Nothing is set"
            sub = pointerInside && unused ? "Click + to add more"
                : edges && corners ? "Double-tap a corner"
                : unused ? "Point here to add more" : ""
        }
        drawText(title, center: NSPoint(x: c.x, y: c.y - 10), font: NSFont.systemFont(ofSize: 16, weight: .semibold).rounded,
                 color: .secondaryLabelColor)
        drawText(sub, center: NSPoint(x: c.x, y: c.y + 13), font: .systemFont(ofSize: 12), color: .tertiaryLabelColor)
    }

    private func drawFinger(_ f: CGPoint) {
        let s = surfaceRect.insetBy(dx: 8, dy: 8)
        let p = NSPoint(x: s.minX + CGFloat(f.x) * s.width, y: s.minY + CGFloat(1 - f.y) * s.height)
        let accent = NSColor.controlAccentColor
        let glowR: CGFloat = 26
        NSGradient(colors: [accent.withAlphaComponent(0.45), accent.withAlphaComponent(0)])?
            .draw(fromCenter: p, radius: 0, toCenter: p, radius: glowR, options: [])
        let dot = NSBezierPath(ovalIn: NSRect(x: p.x - 8, y: p.y - 8, width: 16, height: 16))
        accent.setFill()
        dot.fill()
        NSColor.white.withAlphaComponent(0.9).setStroke()
        dot.lineWidth = 1.5
        dot.stroke()
    }

    private func drawSymbol(_ name: String, center: NSPoint, size: CGFloat, color: NSColor) {
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return }
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        guard let img = base.withSymbolConfiguration(config) else { return }
        let sz = img.size
        img.draw(in: NSRect(x: center.x - sz.width / 2, y: center.y - sz.height / 2, width: sz.width, height: sz.height),
                 from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    private func drawText(_ text: String, center: NSPoint, font: NSFont, color: NSColor) {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let size = (text as NSString).size(withAttributes: attrs)
        (text as NSString).draw(at: NSPoint(x: center.x - size.width / 2, y: center.y - size.height / 2), withAttributes: attrs)
    }

    private func drawText(_ text: String, origin: NSPoint, font: NSFont, color: NSColor) {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let size = (text as NSString).size(withAttributes: attrs)
        (text as NSString).draw(at: NSPoint(x: origin.x, y: origin.y - size.height / 2), withAttributes: attrs)
    }

    // MARK: Myš a nabídky

    override func mouseEntered(with event: NSEvent) { pointerInside = true }

    override func mouseMoved(with event: NSEvent) {
        pointerInside = true
        hoverZone = zone(at: convert(event.locationInWindow, from: nil))
        (hoverZone != nil ? NSCursor.pointingHand : NSCursor.arrow).set()
    }

    override func mouseExited(with event: NSEvent) {
        pointerInside = false
        hoverZone = nil
        NSCursor.arrow.set()
    }

    override func mouseDown(with event: NSEvent) {
        guard let z = zone(at: convert(event.locationInWindow, from: nil)) else { return }
        let r = rect(for: z)
        menu(for: z).popUp(positioning: nil, at: NSPoint(x: r.minX, y: r.maxY + 6), in: self)
    }

    static func name(_ e: TrackpadEdge) -> String {
        switch e {
        case .left: return "Left"
        case .right: return "Right"
        case .top: return "Top"
        case .bottom: return "Bottom"
        }
    }

    static func name(_ c: TrackpadCorner) -> String {
        switch c {
        case .topLeft: return "Top-left"
        case .topRight: return "Top-right"
        case .bottomLeft: return "Bottom-left"
        case .bottomRight: return "Bottom-right"
        }
    }

    static func appName(_ path: String?) -> String? {
        path.map { FileManager.default.displayName(atPath: $0).replacingOccurrences(of: ".app", with: "") }
    }

    private func menu(for zone: Zone) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func item(_ title: String, symbol: String, on: Bool, tag: String) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: #selector(picked(_:)), keyEquivalent: "")
            i.target = self
            i.state = on ? .on : .off
            i.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
            i.representedObject = tag
            return i
        }
        switch zone {
        case .edge(let e):
            let header = NSMenuItem(title: "\(Self.name(e)) edge: slide to change", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            let current = TrackpadPrefs.edge(e)
            for f in [EdgeFunction.volume, .brightness, .keyLight, .tracks] {
                menu.addItem(item(f.title, symbol: f.symbol, on: f == current, tag: "edge:\(e.rawValue):\(f.rawValue)"))
            }
            menu.addItem(.separator())
            menu.addItem(item(EdgeFunction.off.title, symbol: "minus.circle", on: current == .off,
                              tag: "edge:\(e.rawValue):off"))
        case .corner(let c):
            let header = NSMenuItem(title: "\(Self.name(c)) corner: double-tap", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            let current = TrackpadPrefs.corner(c)
            for (i, group) in CornerAction.menuGroups.enumerated() {
                if i > 0 { menu.addItem(.separator()) }
                for a in group {
                    var title = a.title
                    if a == .openApp, let name = Self.appName(TrackpadPrefs.cornerApp(c)) { title = "Open \(name)…" }
                    menu.addItem(item(title, symbol: a == .none ? "minus.circle" : a.symbol, on: a == current,
                                      tag: "corner:\(c.rawValue):\(a.rawValue)"))
                }
            }
        }
        return menu
    }

    @objc private func picked(_ sender: NSMenuItem) {
        guard let tag = sender.representedObject as? String, Self.apply(tag) else { return }
        onChange?()
        needsDisplay = true
    }

    /// Uloží volbu z nabídky („edge:left:volume", „corner:topLeft:lockScreen"). Mapa i nabídky
    /// v nastavení používají stejné kódy. Vrací false, když se nic nezměnilo (zrušený výběr aplikace).
    @discardableResult
    static func apply(_ tag: String) -> Bool {
        let parts = tag.split(separator: ":").map(String.init)
        guard parts.count == 3 else { return false }
        if parts[0] == "edge", let e = TrackpadEdge(rawValue: parts[1]), let f = EdgeFunction(rawValue: parts[2]) {
            TrackpadPrefs.setEdge(e, f)
            return true
        }
        if parts[0] == "corner", let c = TrackpadCorner(rawValue: parts[1]), let a = CornerAction(rawValue: parts[2]) {
            if a == .openApp {
                guard let path = chooseApp() else { return false }
                TrackpadPrefs.setCornerApp(c, path)
            }
            TrackpadPrefs.setCorner(c, a)
            return true
        }
        return false
    }

    private static func chooseApp() -> String? {
        let panel = NSOpenPanel()
        panel.title = "Choose an app"
        panel.prompt = "Choose"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        return panel.runModal() == .OK ? panel.url?.path : nil
    }
}
