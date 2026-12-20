import AppKit
import IOKit

/// Doteky z trackpadu přes systémovou knihovnu MultitouchSupport. Knihovna je soukromá,
/// proto se načítá za běhu (dlopen): chybějící symbol znamená jen „funkce není k dispozici",
/// nikdy pád. Snímky chodí na vlákně knihovny asi 100× za sekundu, ale jen když je prst
/// na ploše — v klidu sensor nestojí nic.
final class TrackpadSensor {
    /// Prst v kontaktu s plochou: normalizované souřadnice 0…1, y roste nahoru.
    struct Contact {
        var x: Double
        var y: Double
    }

    struct Frame {
        /// CACurrentMediaTime v okamžiku příchodu snímku.
        var time: Double
        var contacts: [Contact]
        /// Identita zařízení (adresa MTDeviceRef) — každý trackpad má vlastní rozpoznávání.
        var device: Int
    }

    static let shared = TrackpadSensor()

    /// Volá se na vlákně knihovny, ne na hlavním.
    var onFrame: ((Frame) -> Void)?
    /// Hlavní vlákno: seznam zařízení se změnil (start, probuzení, připojený trackpad).
    var onDevicesChange: (() -> Void)?

    private(set) var running = false
    private var list: CFArray?
    private var devices: [UnsafeMutableRawPointer] = []
    private var sizes: [Int: (w: Double, h: Double)] = [:]
    private var actuators: [Int: CFTypeRef] = [:]
    private var notifyPort: IONotificationPortRef?
    private var notifyIterators: [io_iterator_t] = []
    private var restartWork: DispatchWorkItem?
    private var wakeObservers: [NSObjectProtocol] = []

    // MARK: Symboly

    private typealias CreateList = @convention(c) () -> Unmanaged<CFArray>?
    private typealias GetFamily = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<Int32>) -> Int32
    private typealias GetDims = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>) -> Int32
    private typealias GetID = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt64>) -> Int32
    fileprivate typealias Callback = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
    private typealias Register = @convention(c) (UnsafeMutableRawPointer, Callback) -> Void
    private typealias Start = @convention(c) (UnsafeMutableRawPointer, Int32) -> Int32
    private typealias Stop = @convention(c) (UnsafeMutableRawPointer) -> Int32
    private typealias ActCreate = @convention(c) (UInt64) -> Unmanaged<CFTypeRef>?
    private typealias ActOpen = @convention(c) (CFTypeRef) -> Int32
    private typealias ActClose = @convention(c) (CFTypeRef) -> Int32
    private typealias Actuate = @convention(c) (CFTypeRef, Int32, UInt32, Float, Float) -> Int32

    private struct API {
        let createList: CreateList
        let family: GetFamily?
        let dims: GetDims?
        let deviceID: GetID?
        let register: Register
        let unregister: Register?
        let start: Start
        let stop: Stop?
        let actCreate: ActCreate?
        let actOpen: ActOpen?
        let actClose: ActClose?
        let actuate: Actuate?

        static let shared: API? = {
            guard let h = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW)
            else { return nil }
            func sym<T>(_ name: String, _: T.Type) -> T? {
                dlsym(h, name).map { unsafeBitCast($0, to: T.self) }
            }
            guard let createList = sym("MTDeviceCreateList", CreateList.self),
                  let register = sym("MTRegisterContactFrameCallback", Register.self),
                  let start = sym("MTDeviceStart", Start.self)
            else { return nil }
            return API(createList: createList,
                       family: sym("MTDeviceGetFamilyID", GetFamily.self),
                       dims: sym("MTDeviceGetSensorSurfaceDimensions", GetDims.self),
                       deviceID: sym("MTDeviceGetDeviceID", GetID.self),
                       register: register,
                       unregister: sym("MTUnregisterContactFrameCallback", Register.self),
                       start: start,
                       stop: sym("MTDeviceStop", Stop.self),
                       actCreate: sym("MTActuatorCreateFromDeviceID", ActCreate.self),
                       actOpen: sym("MTActuatorOpen", ActOpen.self),
                       actClose: sym("MTActuatorClose", ActClose.self),
                       actuate: sym("MTActuatorActuate", Actuate.self))
        }()
    }

    static var isAvailable: Bool { API.shared != nil }

    // MARK: Start / stop

    /// Hlavní vlákno.
    func start() {
        guard !running, let api = API.shared else { return }
        running = true
        attach(api)
        watchDevices()
        let nc = NSWorkspace.shared.notificationCenter
        // Po spánku knihovna přestane posílat snímky — zařízení se musí otevřít znovu.
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidBecomeActiveNotification] {
            wakeObservers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.scheduleRestart(after: 1.0)
            })
        }
    }

    func stop() {
        guard running else { return }
        running = false
        restartWork?.cancel()
        restartWork = nil
        for o in wakeObservers { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        wakeObservers = []
        for it in notifyIterators { IOObjectRelease(it) }
        notifyIterators = []
        if let port = notifyPort {
            IONotificationPortDestroy(port)
            notifyPort = nil
        }
        if let api = API.shared { detach(api) }
    }

    private func attach(_ api: API) {
        guard let cf = api.createList()?.takeRetainedValue() else { return }
        list = cf   // zařízení patří seznamu — držet ho, dokud běží
        for obj in (cf as [AnyObject]) {
            let dev = Unmanaged.passUnretained(obj).toOpaque()
            var family: Int32 = 0
            _ = api.family?(dev, &family)
            if family == 112 || family == 113 { continue }   // Magic Mouse — jen trackpady
            let key = Int(bitPattern: dev)
            var w: Int32 = 0, h: Int32 = 0
            if let dims = api.dims, dims(dev, &w, &h) == 0, w > 3000, h > 2000, w < 40000, h < 30000 {
                sizes[key] = (Double(w) / 100, Double(h) / 100)   // setiny milimetru → mm
            }
            var id: UInt64 = 0
            if let getID = api.deviceID, getID(dev, &id) == 0, id != 0,
               let create = api.actCreate, let open = api.actOpen,
               let act = create(id)?.takeRetainedValue(), open(act) == 0 {
                actuators[key] = act
            }
            api.register(dev, trackpadContactCallback)
            _ = api.start(dev, 0)
            devices.append(dev)
        }
        TrackpadController.log("sensor: \(devices.count) trackpad(s), sizes \(sizes.values.map { "\(Int($0.w))×\(Int($0.h)) mm" })")
        onDevicesChange?()
    }

    private func detach(_ api: API) {
        for dev in devices {
            api.unregister?(dev, trackpadContactCallback)
            _ = api.stop?(dev)
        }
        for act in actuators.values { _ = api.actClose?(act) }
        devices = []
        actuators = [:]
        sizes = [:]
        list = nil
    }

    private func scheduleRestart(after delay: Double) {
        restartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.running, let api = API.shared else { return }
            self.detach(api)
            self.attach(api)
        }
        restartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Připojení/odpojení trackpadu (Magic Trackpad přes Bluetooth) → nový seznam zařízení.
    private func watchDevices() {
        guard notifyPort == nil, let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        notifyPort = port
        CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(port).takeUnretainedValue(), .defaultMode)
        let callback: IOServiceMatchingCallback = { _, iterator in
            while case let s = IOIteratorNext(iterator), s != 0 { IOObjectRelease(s) }
            TrackpadSensor.shared.scheduleRestart(after: 1.5)
        }
        for type in [kIOFirstMatchNotification, kIOTerminatedNotification] {
            var it: io_iterator_t = 0
            if IOServiceAddMatchingNotification(port, type, IOServiceMatching("AppleMultitouchDevice"),
                                                callback, nil, &it) == KERN_SUCCESS {
                while case let s = IOIteratorNext(it), s != 0 { IOObjectRelease(s) }   // stávající zařízení
                notifyIterators.append(it)
            }
        }
    }

    // MARK: Data

    /// Fyzická velikost plochy v mm (výchozí, když ji zařízení neprozradí).
    func size(of device: Int) -> (w: Double, h: Double) {
        sizes[device] ?? (120, 75)
    }

    /// Haptické ťuknutí na daném trackpadu (Force Touch). 1 slabé, 2 střední, 3 silné.
    func tick(device: Int, strength: Int) {
        guard strength > 0, let act = actuators[device], let actuate = API.shared?.actuate else { return }
        let id: Int32 = strength >= 3 ? 6 : strength == 2 ? 4 : 3
        _ = actuate(act, id, 0, 0, 0)
    }

    /// Rozbalí pole doteků. Struktura jednoho doteku má na arm64 96 B; u více prstů se
    /// rozložení kontroluje (stav 0…7, souřadnice v rozsahu) — nesedí-li, bere se to
    /// jako „víc prstů", což gesto jen zruší.
    fileprivate func handle(device: UnsafeMutableRawPointer?, touches: UnsafeMutableRawPointer?, count: Int32) {
        guard let onFrame else { return }
        var contacts: [Contact] = []
        if let touches, count > 0 {
            let n = min(Int(count), 12)
            contacts.reserveCapacity(n)
            for i in 0..<n {
                let base = touches + i * 96
                let state = base.loadUnaligned(fromByteOffset: 20, as: Int32.self)
                let x = base.loadUnaligned(fromByteOffset: 32, as: Float.self)
                let y = base.loadUnaligned(fromByteOffset: 36, as: Float.self)
                guard (0...7).contains(state), x.isFinite, y.isFinite,
                      x > -0.25, x < 1.25, y > -0.25, y < 1.25 else {
                    contacts = [Contact(x: 0.5, y: 0.5), Contact(x: 0.5, y: 0.5)]
                    break
                }
                // 3 = dotek začíná, 4 = dotýká se; 5 (zvedá se) a stavy nad plochou se nepočítají
                if state == 3 || state == 4 { contacts.append(Contact(x: Double(x), y: Double(y))) }
            }
        }
        onFrame(Frame(time: CACurrentMediaTime(), contacts: contacts, device: Int(bitPattern: device)))
    }
}

/// C callback knihovny — bez kontextu, proto přes sdílenou instanci.
private let trackpadContactCallback: TrackpadSensor.Callback = { device, touches, count, _, _ in
    TrackpadSensor.shared.handle(device: device, touches: touches, count: count)
    return 0
}
