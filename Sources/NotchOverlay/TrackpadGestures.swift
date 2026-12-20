import Foundation

/// Hrana trackpadu. Kladný směr tahu: nahoru u svislých hran, doprava u vodorovných.
enum TrackpadEdge: String, CaseIterable {
    case left, right, top, bottom
    var isVertical: Bool { self == .left || self == .right }
}

enum TrackpadCorner: String, CaseIterable {
    case topLeft, topRight, bottomLeft, bottomRight
}

/// Kam se dá dvakrát ťuknout.
enum TapTarget: Equatable {
    case corner(TrackpadCorner)
    case bottomEdge
}

/// Nastavení rozpoznávání; rozměry v milimetrech plochy, časy v sekundách.
struct GestureConfig: Equatable {
    var width = 120.0
    var height = 75.0
    /// Šířka pruhu u hrany, ve kterém musí tah začít.
    var edgeWidth = 9.0
    /// Strana čtverce v rohu, kam se ťuká.
    var cornerSize = 14.0
    /// Délka tahu na jeden krok hlasitosti/jasu.
    var step = 3.4
    /// Hrany s plynulou úrovní (hlasitost, jas, podsvícení).
    var slideEdges: Set<TrackpadEdge> = []
    /// Hrany, kde švih přeskočí skladbu.
    var swipeEdges: Set<TrackpadEdge> = []
    /// Rohy s přiřazenou akcí.
    var corners: Set<TrackpadCorner> = []
    var bottomDoubleTap = false
    /// Levá/pravá hrana: tah smí začít jen v této spodní části (1 = celá hrana).
    var activeArea = 1.0
    /// Tah po hraně se počítá jen při držené klávese (zjišťuje ovladač).
    var slidesAllowed = true

    var engageDistance = 2.5
    var swipeDistance = 9.0
    var tapMaxDuration = 0.3
    var tapMaxMove = 2.2
    var doubleTapGap = 0.32
    /// Kolik po fyzickém kliknutí musí prst ještě ležet, aby to nebylo ťuknutí.
    var pressConfirm = 0.025
}

enum GestureEvent: Equatable {
    case slideBegan(TrackpadEdge)
    /// +1 / −1 krok ve směru hrany.
    case step(TrackpadEdge, Int)
    case slideEnded(TrackpadEdge)
    case swipe(TrackpadEdge, Int)
    case doubleTap(TapTarget)
    /// Kliky zadržené kvůli možnému dvojitému ťuknutí: pustit (replay) nebo zahodit.
    case releaseClicks(replay: Bool)
}

/// Čisté rozpoznávání gest z doteků — bez systémových volání, testovatelné syntetickými snímky.
/// Volající zajišťuje, že se nevolá souběžně z víc vláken.
final class GestureRecognizer {
    var config: GestureConfig

    private struct Session {
        var start: Double
        var x0: Double, y0: Double          // mm
        var moved = 0.0
        var candidates: [TrackpadEdge]
        var target: TapTarget?
        var engaged: TrackpadEdge?
        var steps = 0
        var swiped = false
        var cancelled = false
    }

    private var session: Session?
    private var pending: (target: TapTarget, lift: Double)?
    private var pressAt: Double?
    /// Do kdy zahazovat kliky po rozpoznaném dvojitém ťuknutí (ťuknutí → klik chodí s malým zpožděním).
    private(set) var discardClicksUntil = -Double.infinity

    init(config: GestureConfig = GestureConfig()) {
        self.config = config
    }

    /// Prst táhne po hraně → kurzor má stát.
    var holdingPointer: Bool { session?.engaged != nil && session?.cancelled == false }
    /// Hrana, po které se právě táhne.
    var activeEdge: TrackpadEdge? { holdingPointer ? session?.engaged : nil }
    /// Klik teď může patřit ťuknutí do rohu → zadržet ho, než se rozhodne.
    var clicksOnHold: Bool { session?.target != nil || pending != nil }
    /// Čeká první ťuknutí na druhé → volající má zavolat tick po uplynutí okna.
    var waitingForSecondTap: Bool { pending != nil }
    /// Kdy se zvedlo čekající první ťuknutí (pro naplánování kontroly).
    var pendingLiftTime: Double? { pending?.lift }

    func reset() {
        session = nil
        pending = nil
        pressAt = nil
    }

    // MARK: Vstupy

    /// Jeden snímek: souřadnice prstů v kontaktu, normalizované 0…1, y nahoru.
    func process(time t: Double, contacts: [(x: Double, y: Double)]) -> [GestureEvent] {
        var out: [GestureEvent] = []

        if contacts.isEmpty {
            if session != nil { finish(at: t, &out) }
            return out
        }

        let W = config.width, H = config.height
        let px = contacts[0].x * W, py = contacts[0].y * H

        if session == nil {
            begin(at: t, x: px, y: py, &out)
        }
        guard var s = session else { return out }
        defer { session = s }

        if s.cancelled { return out }

        if contacts.count > 1 {
            cancel(&s, &out)
            return out
        }

        // Fyzické kliknutí: prst leží i chvíli po mouseDown → stisk, ne ťuknutí.
        if let press = pressAt, t > press + config.pressConfirm {
            pressAt = nil
            cancel(&s, &out)
            return out
        }

        let dx = px - s.x0, dy = py - s.y0
        s.moved = max(s.moved, (dx * dx + dy * dy).squareRoot())

        if s.target != nil, s.moved > config.tapMaxMove {
            s.target = nil
            out.append(contentsOf: resolvePending(replay: true, includeSelf: true))
        }

        if let edge = s.engaged {
            let along = edge.isVertical ? dy : dx
            if config.swipeEdges.contains(edge) {
                if !s.swiped, abs(along) >= config.swipeDistance {
                    s.swiped = true
                    out.append(.swipe(edge, along > 0 ? 1 : -1))
                }
            } else {
                let target = Int((along / config.step).rounded(.towardZero))
                while s.steps < target { s.steps += 1; out.append(.step(edge, 1)) }
                while s.steps > target { s.steps -= 1; out.append(.step(edge, -1)) }
            }
            return out
        }

        // Ještě nezaháknuto: hrana, podél které se prst zřetelně pohnul.
        var kept: [TrackpadEdge] = []
        for edge in s.candidates {
            let along = edge.isVertical ? dy : dx
            let perp = edge.isVertical ? dx : dy
            let inward: Double
            switch edge {
            case .left: inward = dx
            case .right: inward = -dx
            case .bottom: inward = dy
            case .top: inward = -dy
            }
            if inward > 5 { continue }   // prst odjel od hrany dovnitř → běžný pohyb kurzoru
            if abs(along) >= config.engageDistance, abs(along) >= 1.5 * abs(perp) {
                s.engaged = edge
                s.candidates = []
                if s.target != nil {
                    s.target = nil
                    out.append(contentsOf: resolvePending(replay: true, includeSelf: true))
                }
                out.append(.slideBegan(edge))
                if !config.swipeEdges.contains(edge) {
                    let target = Int((along / config.step).rounded(.towardZero))
                    while s.steps < target { s.steps += 1; out.append(.step(edge, 1)) }
                    while s.steps > target { s.steps -= 1; out.append(.step(edge, -1)) }
                } else if abs(along) >= config.swipeDistance {
                    s.swiped = true
                    out.append(.swipe(edge, along > 0 ? 1 : -1))
                }
                return out
            }
            kept.append(edge)
        }
        s.candidates = kept
        return out
    }

    /// Čas běží i bez snímků: první ťuknutí, ke kterému nepřišlo druhé, pustí své kliky.
    func tick(time t: Double) -> [GestureEvent] {
        guard session == nil, let p = pending, t - p.lift > config.doubleTapGap else { return [] }
        pending = nil
        return [.releaseClicks(replay: true)]
    }

    /// Systém poslal mouseDown (z event tapu). Leží-li prst i po něm, je to fyzický stisk.
    func mouseDown(time t: Double) {
        if session != nil { pressAt = t }
    }

    // MARK: Interní

    private func begin(at t: Double, x: Double, y: Double, _ out: inout [GestureEvent]) {
        let W = config.width, H = config.height, ew = config.edgeWidth, cs = config.cornerSize

        var candidates: [TrackpadEdge] = []
        if config.slidesAllowed {
            for edge in TrackpadEdge.allCases where config.slideEdges.contains(edge) || config.swipeEdges.contains(edge) {
                let inZone: Bool
                switch edge {
                case .left: inZone = x <= ew && y <= config.activeArea * H + 1
                case .right: inZone = x >= W - ew && y <= config.activeArea * H + 1
                case .bottom: inZone = y <= ew
                case .top: inZone = y >= H - ew
                }
                if inZone { candidates.append(edge) }
            }
        }

        var target: TapTarget?
        let left = x <= cs, right = x >= W - cs, bottom = y <= cs, top = y >= H - cs
        let corner: TrackpadCorner? = top && left ? .topLeft : top && right ? .topRight
            : bottom && left ? .bottomLeft : bottom && right ? .bottomRight : nil
        if let corner, config.corners.contains(corner) {
            target = .corner(corner)
        } else if config.bottomDoubleTap, y <= ew {
            target = .bottomEdge
        }

        // Nový dotek mimo čekající ťuknutí nebo po jeho okně → první ťuknutí bylo jen klik.
        if let p = pending, p.target != target || t - p.lift > config.doubleTapGap {
            pending = nil
            out.append(.releaseClicks(replay: true))
        }
        pressAt = nil
        session = Session(start: t, x0: x, y0: y, candidates: candidates, target: target)
    }

    private func finish(at t: Double, _ out: inout [GestureEvent]) {
        guard let s = session else { return }
        session = nil
        pressAt = nil
        if let edge = s.engaged, !s.cancelled {
            out.append(.slideEnded(edge))
            return
        }
        guard !s.cancelled, let target = s.target, t - s.start <= config.tapMaxDuration else {
            if s.target != nil || pending != nil {
                pending = nil
                out.append(.releaseClicks(replay: true))
            }
            return
        }
        if let p = pending, p.target == target, s.start - p.lift <= config.doubleTapGap {
            pending = nil
            discardClicksUntil = t + 0.25
            out.append(.doubleTap(target))
            out.append(.releaseClicks(replay: false))
        } else {
            if pending != nil { out.append(.releaseClicks(replay: true)) }
            pending = (target, t)
        }
    }

    /// Víc prstů nebo fyzický stisk: gesto končí, zadržené kliky se pustí.
    private func cancel(_ s: inout Session, _ out: inout [GestureEvent]) {
        if let edge = s.engaged { out.append(.slideEnded(edge)) }
        s.cancelled = true
        s.engaged = nil
        s.candidates = []
        if s.target != nil || pending != nil {
            s.target = nil
            pending = nil
            out.append(.releaseClicks(replay: true))
        }
    }

    /// Dotek přestal být ťuknutím → čekající první ťuknutí i vlastní kliky se pustí.
    private func resolvePending(replay: Bool, includeSelf: Bool) -> [GestureEvent] {
        if pending != nil || includeSelf {
            pending = nil
            return [.releaseClicks(replay: replay)]
        }
        return []
    }
}
