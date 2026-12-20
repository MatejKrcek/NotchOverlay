import Foundation

// Rozpoznávání gest trackpadu na syntetických dotecích (bez trackpadu, bez oprávnění).
// Spuštění z kořene repa:
// swiftc -target arm64-apple-macos13.0 Sources/NotchOverlay/[A-Z]*.swift Tests/TrackpadTests.swift -o bin/TrackpadTests && bin/TrackpadTests
@main
enum TrackpadTests {
    static var failures = 0

    static func check(_ ok: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
        if ok {
            print("ok   \(name)")
        } else {
            failures += 1
            print("FAIL \(name) \(detail())")
        }
    }

    /// Plocha 120 × 75 mm; souřadnice v testech jsou v mm, y nahoru.
    static func recognizer(_ edit: (inout GestureConfig) -> Void) -> GestureRecognizer {
        var c = GestureConfig()
        c.width = 120
        c.height = 75
        edit(&c)
        return GestureRecognizer(config: c)
    }

    static func at(_ x: Double, _ y: Double) -> [(x: Double, y: Double)] { [(x / 120, y / 75)] }

    /// Tah jedním prstem z bodu do bodu po milimetrech, snímek po 10 ms; vrací události a konečný čas.
    static func drag(_ r: GestureRecognizer, from a: (Double, Double), to b: (Double, Double), start t0: Double,
                     lift: Bool = true) -> (events: [GestureEvent], end: Double, held: Bool) {
        var events: [GestureEvent] = []
        let dist = max(abs(b.0 - a.0), abs(b.1 - a.1))
        let n = max(1, Int(dist))
        var t = t0
        var held = false
        for i in 0...n {
            let f = Double(i) / Double(n)
            events += r.process(time: t, contacts: at(a.0 + (b.0 - a.0) * f, a.1 + (b.1 - a.1) * f))
            held = held || r.holdingPointer
            t += 0.01
        }
        if lift { events += r.process(time: t, contacts: []) }
        return (events, t, held)
    }

    static func tap(_ r: GestureRecognizer, _ x: Double, _ y: Double, start t: Double, length: Double = 0.08) -> [GestureEvent] {
        var e = r.process(time: t, contacts: at(x, y))
        e += r.process(time: t + length / 2, contacts: at(x + 0.3, y))
        e += r.process(time: t + length, contacts: [])
        return e
    }

    static func steps(_ events: [GestureEvent], _ edge: TrackpadEdge) -> Int {
        events.reduce(0) { sum, e in if case .step(edge, let d) = e { return sum + d } else { return sum } }
    }

    static func main() {
        // 1. Pravá hrana nahoru: začne tah, 20 mm / 3,4 mm = 5 kroků, kurzor drží, konec tahu.
        do {
            let r = recognizer { $0.slideEdges = [.right] }
            let d = drag(r, from: (116, 20), to: (116, 40), start: 0)
            check(d.events.first == .slideBegan(.right), "right edge: slide begins", "\(d.events)")
            check(steps(d.events, .right) == 5, "right edge: 5 steps up", "\(steps(d.events, .right))")
            check(d.events.last == .slideEnded(.right), "right edge: slide ends on lift")
            check(d.held, "right edge: pointer held while sliding")
            check(!r.holdingPointer, "right edge: pointer released after lift")
        }
        // 2. Dolů a zpátky: kroky se odečítají.
        do {
            let r = recognizer { $0.slideEdges = [.right] }
            var d = drag(r, from: (116, 50), to: (116, 30), start: 0, lift: false)
            check(steps(d.events, .right) == -5, "right edge: 5 steps down", "\(steps(d.events, .right))")
            d = drag(r, from: (116, 30), to: (116, 40), start: d.end)
            check(steps(d.events, .right) == 3, "right edge: back up 3 steps", "\(steps(d.events, .right))")
        }
        // 3. Uprostřed plochy nic.
        do {
            let r = recognizer { $0.slideEdges = [.right, .left]; $0.swipeEdges = [.bottom] }
            let d = drag(r, from: (60, 30), to: (60, 60), start: 0)
            check(d.events.isEmpty, "middle: no gesture", "\(d.events)")
        }
        // 4. Od hrany dovnitř = běžný pohyb kurzoru.
        do {
            let r = recognizer { $0.slideEdges = [.right] }
            let d = drag(r, from: (117, 30), to: (90, 33), start: 0)
            check(d.events.isEmpty, "edge inward: no gesture", "\(d.events)")
        }
        // 5. Dva prsty u hrany (scroll) nic nespustí.
        do {
            let r = recognizer { $0.slideEdges = [.right] }
            var events: [GestureEvent] = []
            for i in 0...20 {
                let y = 20 + Double(i)
                events += r.process(time: Double(i) * 0.01, contacts: [(116 / 120, y / 75), (100 / 120, y / 75)])
            }
            events += r.process(time: 0.3, contacts: [])
            check(events.isEmpty, "two fingers: no gesture", "\(events)")
        }
        // 6. Druhý prst během tahu tah ukončí.
        do {
            let r = recognizer { $0.slideEdges = [.right] }
            let d = drag(r, from: (116, 20), to: (116, 30), start: 0, lift: false)
            let e = r.process(time: d.end, contacts: [(116 / 120, 30 / 75), (90 / 120, 30 / 75)])
            check(e == [.slideEnded(.right)], "second finger cancels slide", "\(e)")
            let more = drag(r, from: (116, 30), to: (116, 50), start: d.end + 0.01)
            check(steps(more.events, .right) == 0, "cancelled slide stays cancelled", "\(more.events)")
        }
        // 7. Dvojité ťuknutí do rohu: kliky drží, pak se zahodí a přijde akce.
        do {
            let r = recognizer { $0.corners = [.topLeft] }
            var e = r.process(time: 0, contacts: at(5, 70))
            check(r.clicksOnHold, "corner: clicks on hold during first tap")
            e += r.process(time: 0.08, contacts: [])
            check(r.clicksOnHold && r.waitingForSecondTap, "corner: waiting for second tap")
            e += tap(r, 6, 69, start: 0.25)
            check(e.contains(.doubleTap(.corner(.topLeft))), "corner: double tap", "\(e)")
            check(e.last == .releaseClicks(replay: false), "corner: clicks dropped", "\(e)")
            check(!r.clicksOnHold, "corner: nothing on hold after double tap")
            check(r.discardClicksUntil > 0.33, "corner: late clicks discarded")
        }
        // 8. Jedno ťuknutí: po okně se klik pustí.
        do {
            let r = recognizer { $0.corners = [.topLeft] }
            var e = tap(r, 5, 70, start: 0)
            e += r.tick(time: 0.2)
            check(e.isEmpty, "single tap: still waiting at 0.2 s", "\(e)")
            e += r.tick(time: 0.5)
            check(e == [.releaseClicks(replay: true)], "single tap: click replayed", "\(e)")
        }
        // 9. Pomalé druhé ťuknutí = dva samostatné kliky.
        do {
            let r = recognizer { $0.corners = [.topLeft] }
            var e = tap(r, 5, 70, start: 0)
            e += tap(r, 5, 70, start: 0.6)
            check(!e.contains(.doubleTap(.corner(.topLeft))), "slow taps: no double tap", "\(e)")
            check(e.first == .releaseClicks(replay: true), "slow taps: first click replayed", "\(e)")
        }
        // 10. Fyzické kliknutí v rohu: prst leží i po mouseDown → stisk, ne ťuknutí.
        do {
            let r = recognizer { $0.corners = [.bottomLeft] }
            var e = r.process(time: 0, contacts: at(5, 5))
            r.mouseDown(time: 0.05)
            e += r.process(time: 0.06, contacts: at(5, 5))
            e += r.process(time: 0.09, contacts: at(5, 5))
            check(e == [.releaseClicks(replay: true)], "physical click: released at once", "\(e)")
            check(!r.clicksOnHold, "physical click: nothing held")
            e = r.process(time: 0.15, contacts: [])
            e += tap(r, 5, 5, start: 0.25)
            check(!e.contains(.doubleTap(.corner(.bottomLeft))), "physical click + tap: no double tap", "\(e)")
        }
        // 11. Ťuknutí pro kliknutí: mouseDown přijde až po zvednutí → zůstane ťuknutím.
        do {
            let r = recognizer { $0.corners = [.bottomLeft] }
            var e = r.process(time: 0, contacts: at(5, 5))
            r.mouseDown(time: 0.07)          // klik dorazil těsně před snímkem se zvednutím
            e += r.process(time: 0.08, contacts: [])
            e += tap(r, 5, 5, start: 0.25)
            check(e.contains(.doubleTap(.corner(.bottomLeft))), "tap-to-click: double tap still works", "\(e)")
        }
        // 12. Švih po spodní hraně přeskočí skladbu jednou.
        do {
            let r = recognizer { $0.swipeEdges = [.bottom] }
            let d = drag(r, from: (40, 4), to: (65, 4), start: 0)
            let swipes = d.events.filter { if case .swipe = $0 { return true } else { return false } }
            check(swipes == [.swipe(.bottom, 1)], "bottom swipe: one next", "\(d.events)")
            let back = drag(r, from: (70, 4), to: (45, 4), start: 1)
            check(back.events.contains(.swipe(.bottom, -1)), "bottom swipe: previous", "\(back.events)")
        }
        // 13. Aktivní oblast: polovina hrany zdola.
        do {
            let r = recognizer { $0.slideEdges = [.right]; $0.activeArea = 0.5 }
            let high = drag(r, from: (116, 60), to: (116, 70), start: 0)
            check(high.events.isEmpty, "active area: upper half ignored", "\(high.events)")
            let low = drag(r, from: (116, 10), to: (116, 25), start: 1)
            check(low.events.first == .slideBegan(.right), "active area: lower half slides", "\(low.events)")
        }
        // 14. Bez držené klávesy se tah nepočítá.
        do {
            let r = recognizer { $0.slideEdges = [.right]; $0.slidesAllowed = false }
            let d = drag(r, from: (116, 20), to: (116, 40), start: 0)
            check(d.events.isEmpty, "require key: no slide without key", "\(d.events)")
        }
        // 15. Z rohu podél hrany = tah, ne ťuknutí; kliky se pustí.
        do {
            let r = recognizer { $0.corners = [.bottomLeft]; $0.slideEdges = [.left] }
            let d = drag(r, from: (4, 4), to: (4, 24), start: 0)
            check(d.events.contains(.slideBegan(.left)), "corner → edge: slide", "\(d.events)")
            check(d.events.contains(.releaseClicks(replay: true)), "corner → edge: held clicks released", "\(d.events)")
            check(!r.clicksOnHold, "corner → edge: nothing held")
        }
        // 16. Roh bez akce kliky nedrží.
        do {
            let r = recognizer { $0.corners = [.topLeft] }
            _ = r.process(time: 0, contacts: at(115, 70))
            check(!r.clicksOnHold, "unassigned corner: clicks pass")
        }
        // 17. Dvojité ťuknutí na spodní hranu (přehrát/pozastavit).
        do {
            let r = recognizer { $0.bottomDoubleTap = true }
            var e = tap(r, 60, 3, start: 0)
            e += tap(r, 61, 3, start: 0.2)
            check(e.contains(.doubleTap(.bottomEdge)), "bottom edge double tap", "\(e)")
        }

        print(failures == 0 ? "\nAll trackpad tests passed." : "\n\(failures) failed.")
        exit(failures == 0 ? 0 : 1)
    }
}
