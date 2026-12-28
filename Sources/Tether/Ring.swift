import AppKit
import CoreBluetooth

// The Mac side of the Tether ring, which is still being made.

struct RingTouch: Equatable {
    var ms: UInt16
    var down: Bool
    var position: UInt8

    init(ms: UInt16, down: Bool, position: UInt8) { self.ms = ms; self.down = down; self.position = position }

    init?(_ d: Data) {
        let b = [UInt8](d)
        guard b.count >= 6, b[0] == 1, b[4] <= 1 else { return nil }
        self.init(ms: UInt16(b[2]) | UInt16(b[3]) << 8, down: b[4] == 1, position: b[5])
    }
}

struct RingMotion: Equatable {
    var ms: UInt16
    /// Degrees per second.
    var gx: Double, gy: Double, gz: Double

    init(ms: UInt16, gx: Double, gy: Double, gz: Double) { self.ms = ms; self.gx = gx; self.gy = gy; self.gz = gz }

    init?(_ d: Data) {
        let b = [UInt8](d)
        guard b.count >= 16, b[0] == 1 else { return nil }
        func n(_ i: Int) -> Double { Double(Int16(bitPattern: UInt16(b[i]) | UInt16(b[i + 1]) << 8)) / 10 }
        self.init(ms: UInt16(b[2]) | UInt16(b[3]) << 8, gx: n(4), gy: n(6), gz: n(8))
    }
}

enum RingGesture: String, CaseIterable {
    case tap, doubleTap, swipeForward, swipeBack, flickLeft, flickRight

    var title: String {
        switch self {
        case .tap: "Tap"
        case .doubleTap: "Double tap"
        case .swipeForward: "Swipe forward"
        case .swipeBack: "Swipe back"
        case .flickLeft: "Flick left"
        case .flickRight: "Flick right"
        }
    }
}

/// Turns touches and motion into gestures. Motion counts only while a finger is on the ring.
struct GestureReader {
    enum Output: Equatable { case gesture(RingGesture), move(Double, Double) }

    static let tapMax = 250, doubleGap = 300, holdAfter = 400, swipe = 80, still = 30
    static let flickSpeed = 300.0
    /// Pixels per degree of hand movement, and the shake that's ignored.
    static let gain = 14.0, deadzone = 1.5

    private var start: RingTouch?
    private var last: RingTouch?
    private var used = false            // this touch already did something
    private var pointing = false
    private var waitingTap: UInt16?     // when the first tap ended
    private var lastMotion: UInt16?

    /// The ring's clock wraps every 65 seconds; this stays right across the wrap.
    static func since(_ a: UInt16, _ b: UInt16) -> Int { Int(b &- a) }

    mutating func touch(_ t: RingTouch) -> [Output] {
        var out = time(t.ms)
        if t.down {
            guard let s = start else {
                start = t; last = t; used = false; pointing = false; lastMotion = nil
                return out
            }
            last = t
            let moved = Int(t.position) - Int(s.position)
            if !used, !pointing, abs(moved) >= Self.swipe {
                used = true
                waitingTap = nil
                out.append(.gesture(moved > 0 ? .swipeForward : .swipeBack))
            }
            return out
        }
        guard let s = start, let l = last else { return out }
        start = nil
        let moved = abs(Int(l.position) - Int(s.position))
        guard !used, !pointing, Self.since(s.ms, t.ms) <= Self.tapMax, moved < Self.still else {
            waitingTap = nil
            return out
        }
        if waitingTap != nil {
            waitingTap = nil
            out.append(.gesture(.doubleTap))
        } else {
            waitingTap = t.ms
        }
        return out
    }

    mutating func motion(_ m: RingMotion) -> [Output] {
        guard let s = start, let l = last else { return time(m.ms) }
        defer { lastMotion = m.ms }
        if used { return [] }
        if !pointing, abs(m.gz) >= Self.flickSpeed {
            used = true
            waitingTap = nil
            return [.gesture(m.gz > 0 ? .flickLeft : .flickRight)]
        }
        if !pointing, Self.since(s.ms, m.ms) >= Self.holdAfter, abs(Int(l.position) - Int(s.position)) < Self.still {
            pointing = true
            // Tap, then hold: the tap was a tap of its own.
            if waitingTap != nil { waitingTap = nil; return [.gesture(.tap)] }
        }
        // A gap of more than a tenth of a second is a lost connection, not one big move.
        guard pointing, let before = lastMotion, case let gap = Self.since(before, m.ms), gap > 0, gap <= 100 else { return [] }
        func step(_ speed: Double) -> Double { abs(speed) < Self.deadzone ? 0 : speed * Double(gap) / 1000 * Self.gain }
        let dx = -step(m.gz), dy = -step(m.gx)
        return dx == 0 && dy == 0 ? [] : [.move(dx, dy)]
    }

    /// A single tap is only sure once no second one came.
    mutating func time(_ now: UInt16) -> [Output] {
        guard start == nil, let w = waitingTap, Self.since(w, now) > Self.doubleGap else { return [] }
        waitingTap = nil
        return [.gesture(.tap)]
    }

    var isWaitingForSecondTap: Bool { waitingTap != nil }

    /// Finger lifted without us hearing it, for example when the connection dropped.
    mutating func reset() { self = GestureReader() }
}

/// What a gesture can be set to. Nothing here can send, delete or type by itself.
enum RingAction: String, CaseIterable {
    case nothing, click, scrollDown, scrollUp, playPause, nextTrack, previousTrack, volumeUp, volumeDown
    case desktopLeft, desktopRight, missionControl, backToWork, tellTether

    var title: String {
        switch self {
        case .nothing: "Nothing"
        case .click: "Click"
        case .scrollDown: "Scroll down"
        case .scrollUp: "Scroll up"
        case .playPause: "Play or pause"
        case .nextTrack: "Next track"
        case .previousTrack: "Previous track"
        case .volumeUp: "Volume up"
        case .volumeDown: "Volume down"
        case .desktopLeft: "Desktop to the left"
        case .desktopRight: "Desktop to the right"
        case .missionControl: "Mission Control"
        case .backToWork: "Back to my task"
        case .tellTether: "Talk to Tether"
        }
    }

    var control: ControlAction? {
        switch self {
        case .nothing, .backToWork, .tellTether: nil
        case .click: .clickHere
        case .scrollDown: .scroll(-6)
        case .scrollUp: .scroll(6)
        case .playPause: .media(.playPause)
        case .nextTrack: .media(.next)
        case .previousTrack: .media(.previous)
        case .volumeUp: .media(.volumeUp)
        case .volumeDown: .media(.volumeDown)
        case .desktopLeft: .press(KeyPress(code: 123, flags: [.maskControl, .maskSecondaryFn], words: "Control Left"))
        case .desktopRight: .press(KeyPress(code: 124, flags: [.maskControl, .maskSecondaryFn], words: "Control Right"))
        case .missionControl: .press(KeyPress(code: 126, flags: [.maskControl, .maskSecondaryFn], words: "Control Up"))
        }
    }

    static let standard: [RingGesture: RingAction] = [
        .tap: .click, .doubleTap: .playPause, .swipeForward: .scrollDown, .swipeBack: .scrollUp, .flickLeft: .desktopLeft, .flickRight: .desktopRight,
    ]
}

/// Finds, pairs with and listens to the ring. Bluetooth isn't touched until you press Pair.
@MainActor
final class RingLink: NSObject, ObservableObject {
    enum State: Equatable { case none, searching, connecting, connected, away, blocked(String) }

    nonisolated static let service = CBUUID(string: "7E7E0001-7A1D-4C5B-9B1E-52494E470001")
    nonisolated static let touch = CBUUID(string: "7E7E0002-7A1D-4C5B-9B1E-52494E470001")
    nonisolated static let motion = CBUUID(string: "7E7E0003-7A1D-4C5B-9B1E-52494E470001")
    nonisolated static let battery = CBUUID(string: "180F"), batteryLevel = CBUUID(string: "2A19")

    weak var model: AppModel?
    @Published private(set) var state = State.none
    @Published private(set) var found: [(id: UUID, name: String)] = []
    @Published private(set) var charge: Int?
    @Published var map: [RingGesture: RingAction] = {
        let saved = UserDefaults.standard.dictionary(forKey: "ringMap") as? [String: String] ?? [:]
        return RingAction.standard.merging(saved.compactMap { k, v in RingGesture(rawValue: k).flatMap { g in RingAction(rawValue: v).map { (g, $0) } } }) { $1 }
    }() {
        didSet { UserDefaults.standard.set(Dictionary(uniqueKeysWithValues: map.map { ($0.key.rawValue, $0.value.rawValue) }), forKey: "ringMap") }
    }

    private var central: CBCentralManager?
    private var seen: [UUID: CBPeripheral] = [:]
    private var ring: CBPeripheral?
    private var reader = GestureReader()
    private var tapTimer: Task<Void, Never>?
    private var savedID: UUID? {
        get { UserDefaults.standard.string(forKey: "ringID").flatMap(UUID.init) }
        set { UserDefaults.standard.set(newValue?.uuidString, forKey: "ringID") }
    }

    /// On launch: reconnect only if you paired a ring before.
    func start() { if savedID != nil { wake() } }

    func search() { found = []; seen = [:]; state = .searching; wake() }

    func pick(_ id: UUID) {
        guard let p = seen[id] else { return }
        savedID = id
        connect(p)
    }

    func forget() {
        if let ring { central?.cancelPeripheralConnection(ring) }
        central?.stopScan()
        ring = nil; savedID = nil; found = []; seen = [:]; charge = nil; state = .none
        reader.reset()
    }

    private func wake() {
        if central == nil { central = CBCentralManager(delegate: self, queue: .main) } else { ready() }
    }

    private func ready() {
        guard let central else { return }
        switch central.state {
        case .poweredOn:
            if state != .searching, let id = savedID {
                if let p = central.retrievePeripherals(withIdentifiers: [id]).first { connect(p) } else { state = .away }
            } else if state == .searching {
                central.scanForPeripherals(withServices: [Self.service])
            }
        case .unauthorized: state = .blocked("Allow Bluetooth for Tether in System Settings")
        case .poweredOff: state = .blocked("Bluetooth is off")
        case .unsupported: state = .blocked("This Mac has no Bluetooth")
        default: break
        }
    }

    private func connect(_ p: CBPeripheral) {
        central?.stopScan()
        ring = p
        p.delegate = self
        state = .connecting
        central?.connect(p)   // never times out: it connects whenever the ring comes near
    }

    // MARK: Gestures to actions

    func receive(_ d: Data, from id: CBUUID) {
        switch id {
        case Self.touch: if let t = RingTouch(d) { handle(reader.touch(t)); waitForSecondTap(after: t.ms) }
        case Self.motion: if let m = RingMotion(d) { handle(reader.motion(m)) }
        case Self.batteryLevel: charge = d.first.map(Int.init)
        default: break
        }
    }

    /// No messages come after the finger lifts, so the Mac's own clock ends the wait.
    private func waitForSecondTap(after ms: UInt16) {
        tapTimer?.cancel()
        guard reader.isWaitingForSecondTap else { return }
        tapTimer = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(GestureReader.doubleGap + 20))
            guard !Task.isCancelled, let self else { return }
            handle(reader.time(ms &+ UInt16(GestureReader.doubleGap + 20)))
        }
    }

    private func handle(_ out: [GestureReader.Output]) {
        guard let control = model?.control, control.level != .off else { return }
        for o in out {
            switch o {
            case .move(let dx, let dy): control.direct(.movePointer(dx, dy))
            case .gesture(let g):
                let action = map[g] ?? .nothing
                Log.info("[ring] \(g.rawValue) → \(action.rawValue)")
                switch action {
                case .backToWork: model?.backToWork()
                case .tellTether: control.talk()
                default: if let c = action.control { control.direct(c) }
                }
            }
        }
    }
}

extension RingLink: CBCentralManagerDelegate, CBPeripheralDelegate {
    nonisolated func centralManagerDidUpdateState(_ c: CBCentralManager) { MainActor.assumeIsolated { ready() } }

    nonisolated func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        MainActor.assumeIsolated {
            guard seen[p.identifier] == nil else { return }
            seen[p.identifier] = p
            found.append((p.identifier, p.name ?? "Ring"))
        }
    }

    nonisolated func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        MainActor.assumeIsolated { reader.reset(); p.discoverServices([Self.service, Self.battery]) }
    }

    nonisolated func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            reader.reset()
            guard savedID == p.identifier else { return }
            state = .away
            central?.connect(p)
        }
    }

    nonisolated func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            Log.error("[ring] couldn't connect: \(error?.localizedDescription ?? "unknown")")
            state = .away
        }
    }

    nonisolated func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        for s in p.services ?? [] { p.discoverCharacteristics(nil, for: s) }
    }

    nonisolated func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        for c in s.characteristics ?? [] where [Self.touch, Self.motion, Self.batteryLevel].contains(c.uuid) {
            p.setNotifyValue(true, for: c)
            if c.uuid == Self.batteryLevel { p.readValue(for: c) }
        }
    }

    nonisolated func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated {
            guard c.uuid == Self.touch else { return }
            if let error { Log.error("[ring] pairing failed: \(error.localizedDescription)"); state = .blocked("Pairing didn't work. Forget the ring and try again") } else { state = .connected }
        }
    }

    nonisolated func peripheral(_ p: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated { if let d = c.value { receive(d, from: c.uuid) } }
    }
}
