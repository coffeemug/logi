// A mouse's wheel: taking it over, its settings, and reading its movement.

import Foundation

// 0x2121 wheel mode bits
let modeDivert: UInt8 = 0x01, modeHiRes: UInt8 = 0x02, modeInvert: UInt8 = 0x04
// 0x2110 wheel modes
let freeSpin: UInt8 = 1, ratcheted: UInt8 = 2
let smartShiftOff: UInt8 = 0xFF  // auto-disengage threshold meaning "never switch"

/// Multiplier, ratchets per rotation and wheel diameter (mm) from a 0x2121
/// getWheelCapability reply. Older mice (such as the MX Master 2S) only populate the
/// first two bytes and leave ratchets and diameter at 0.
func wheelGeometry(caps: [UInt8]) -> (multiplier: Int, ratchets: Int, diameterMM: Int) {
    let rawMultiplier = caps.count > 0 ? Int(caps[0]) : 0
    let rawRatchets = caps.count > 2 ? Int(caps[2]) : 0
    let rawDiameter = caps.count > 3 ? Int(caps[3]) : 0
    let multiplier = rawMultiplier > 0 ? rawMultiplier : 1
    let ratchets = rawRatchets > 0 ? rawRatchets : 24  // 0 = not reported; 24 is a standard MX wheel
    let diameterMM = rawDiameter > 0 ? rawDiameter : 24  // 0 = not reported; 24 is the MX Master wheel
    return (multiplier, ratchets, diameterMM)
}

/// Owns the mouse's wheel configuration for the lifetime of a connection.
final class Wheel {
    let dev: Device
    let id: String       // what tells this mouse from every other: its unit ID
    var forceSent = 0.0  // when the force was last changed
    var sent = 0.0       // when any setting was last sent
    private var unconfirmed: [(index: UInt8, function: UInt8)] = []  // settings sent, not yet acknowledged
    private let hiResIndex: UInt8
    private let smart: Int          // the SmartShift feature the mouse has
    private let smartGet: Int, smartSet: Int
    private let smartIndex: UInt8
    let tunable: Bool               // the ratchet force can be set
    private let wirelessIndex: UInt8?
    let multiplier: Int, ratchets: Int
    let countsPerRotation: Int
    let diameterMM: Int
    let circumferenceMM: Double
    private let savedMode: UInt8
    var hires: Bool                 // high-resolution reports (else one count per notch)
    var force: Int                  // ratchet force in percent; 0 = free-spin
    private(set) var ratchetForce: Int  // the force the ratchet last had, or would have: for switching it on
    /// Set when the button behind the wheel is pressed: the mouse itself then turns
    /// the ratchet on (true) or off, and says so. Taken by whoever acts on it.
    var buttonRatchet: Bool?
    /// Set when the mouse changed the ratchet at a moment when that couldn't be told
    /// from the answer to a change made here: the force is to be sent again, to be
    /// sure the mouse and the app agree.
    var resend = false
    let dpis: [Int]                 // the DPI values the sensor allows; none = can't be set
    var dpi: Int?
    private let dpiIndex: UInt8?
    // The side wheel, on a mouse that has one. It is diverted along with the main
    // wheel: its turning comes here, and not to the OS (which scrolls sideways by it).
    private let thumbIndex: UInt8?
    private var thumbInvert: UInt8 = 0   // the mouse's own setting, kept as it is
    private(set) var thumbPerTurn = 120  // counts in a full turn, diverted
    var thumbCounts = 0             // how far it has turned since this was last taken
    var side = SideMode.scroll      // what turning it does
    /// Its diameter, which the mouse doesn't say and no specification gives: taken to
    /// be half the main wheel's.
    var sideDiameterMM: Double { Double(diameterMM) / 2 }
    // The buttons that can be given something to do. One that is given something
    // other than its own is diverted: its presses come here, and the mouse and the
    // OS make nothing of them.
    private let controlsIndex: UInt8?
    let controls: [Button]          // those this mouse has, in the order they are shown
    var actions: [Button: Action] = [:]      // what each does
    private var diverted: [Button: Bool] = [:]  // as the mouse was last told
    private var held: Set<Int> = []  // the diverted buttons that are down, by control ID
    private var tapped = false      // the side wheel is saying it was tapped
    /// Presses and releases of diverted buttons, and taps, since this was last
    /// taken. A tap is a press and a release at once.
    var presses: [(button: Button, down: Bool)] = []

    init(_ dev: Device) throws {
        self.dev = dev
        guard let hiResIndex = try dev.feature(featureHiResWheel) else {
            throw HIDError.missing("\(dev.name): no hi-res wheel")
        }
        self.hiResIndex = hiResIndex
        // The MX Master 3S has SmartShift, with get = fn 0 and set = fn 1 and no force
        // setting. The MX Master 4 and MX Anywhere 3S have SmartShift Enhanced, where
        // fn 0 is capabilities and get/set move up one.
        if let index = try dev.feature(featureSmartShift) {
            (smart, smartGet, smartSet, smartIndex) = (featureSmartShift, 0, 1, index)
        } else if let index = try dev.feature(featureSmartShiftEnhanced) {
            (smart, smartGet, smartSet, smartIndex) = (featureSmartShiftEnhanced, 1, 2, index)
        } else {
            throw HIDError.missing("\(dev.name): no SmartShift feature; can't control the ratchet")
        }
        // Only SmartShift Enhanced can set the ratchet force, and only if the mouse says so.
        tunable = try smart == featureSmartShiftEnhanced && dev.call(smart, 0)[0] & 1 != 0
        wirelessIndex = try dev.feature(featureWirelessStatus)
        let caps = try dev.call(featureHiResWheel, 0)
        let geometry = wheelGeometry(caps: caps)
        multiplier = geometry.multiplier
        ratchets = geometry.ratchets
        countsPerRotation = multiplier * ratchets
        diameterMM = geometry.diameterMM
        circumferenceMM = Double.pi * Double(diameterMM)
        // The unit ID: four bytes that are this one mouse's own. Its settings are kept
        // under it. A mouse that won't say goes by its name.
        var id = dev.name
        if try dev.feature(featureDeviceInfo) != nil, let info = try? dev.call(featureDeviceInfo, 0) {
            let unit = info[1...4]
            if unit.contains(where: { $0 != 0 }) {
                id = unit.map { String(format: "%02X", $0) }.joined()
            }
        }
        self.id = id
        savedMode = try dev.call(featureHiResWheel, 1)[0]
        // High-resolution reports, or one count per notch: as the mouse has it now.
        hires = savedMode & modeHiRes != 0
        // The ratchet as the mouse has it now: force in percent, 0 = free-spin. A mouse
        // that can't set its force is at 100 when ratcheted.
        let state = try dev.call(smart, smartGet)
        force = state[0] == freeSpin ? 0 : tunable ? (state[2] != 0 ? Int(state[2]) : 100) : 100
        ratchetForce = tunable && state[2] != 0 ? Int(state[2]) : 100
        // The pointer's DPI: the values the sensor allows (none = can't be set), and
        // the one it is at.
        var dpis: [Int] = []
        var dpi: Int? = nil
        if try dev.feature(featureDPI) != nil {
            dpis = dpiList(Array(try dev.call(featureDPI, 1, [0])[1...]))
            if !dpis.isEmpty {
                let r = try dev.call(featureDPI, 2, [0])
                dpi = Int(r[1]) << 8 | Int(r[2])
            }
        }
        self.dpis = dpis
        self.dpi = dpi
        dpiIndex = dpis.isEmpty ? nil : try dev.feature(featureDPI)
        thumbIndex = try dev.feature(featureThumbWheel)
        if thumbIndex != nil {
            // fn 0: the native resolution, then the diverted one, 16 bits each.
            let info = try dev.call(featureThumbWheel, 0)
            let resolution = Int(info[2]) << 8 | Int(info[3])
            if resolution > 0 { thumbPerTurn = resolution }
            // fn 1: the reporting mode (1 = diverted), then whether it is inverted.
            thumbInvert = try dev.call(featureThumbWheel, 1)[1]
        }
        // The buttons the mouse has, of those known here, that it will divert.
        controlsIndex = try dev.feature(featureControls)
        var has: Set<Button> = []
        if controlsIndex != nil {
            let count = Int(try dev.call(featureControls, 0)[0])
            for at in 0..<count {
                // fn 1: the control's ID, its task, then flags: 0x20 = can be diverted.
                let info = try dev.call(featureControls, 1, [UInt8(at)])
                let control = Int(info[0]) << 8 | Int(info[1])
                if info[4] & 0x20 != 0, let button = Button.allCases.first(where: { $0.control == control }) {
                    has.insert(button)
                }
            }
        }
        if thumbIndex != nil { has.insert(.tap) }
        controls = Button.allCases.filter { has.contains($0) }
        actions = LogiCore.actions(saved: nil, for: controls, sideWheel: thumbIndex != nil)
    }

    /// Have a button's presses sent here, or leave them to the mouse.
    private func divertMessage(_ button: Button, _ on: Bool) -> [UInt8]? {
        guard let control = button.control else { return nil }
        // fn 3: the control, then flags: 1 = divert, 2 = and that is being set.
        return [UInt8(control >> 8), UInt8(control & 0xFF), on ? 0x03 : 0x02, 0, 0]
    }

    private func wanted(_ button: Button) -> Bool {
        button.diverted(for: actions[button] ?? button.usual)
    }

    /// A button whose presses go to the wrong place for what it now does, if any.
    var misdirected: Button? {
        controls.first { $0.control != nil && diverted[$0] != wanted($0) }
    }

    /// Set that right. Like setForce, doesn't wait for the reply.
    func direct(_ button: Button, now: Double) throws {
        guard let index = controlsIndex, let message = divertMessage(button, wanted(button)) else { return }
        diverted[button] = wanted(button)
        try send(index, 3, message, now: now)
    }

    /// The settings as the mouse has them now.
    func state() throws -> (force: Int, hires: Bool, dpi: Int?) {
        let mode = try dev.call(featureHiResWheel, 1)[0]
        let smartState = try dev.call(smart, smartGet)
        let force = smartState[0] == freeSpin ? 0
            : tunable ? (smartState[2] != 0 ? Int(smartState[2]) : 100) : 100
        var dpi: Int? = nil
        if !dpis.isEmpty {
            let r = try dev.call(featureDPI, 2, [0])
            dpi = Int(r[1]) << 8 | Int(r[2])
        }
        return (force, mode & modeHiRes != 0, dpi)
    }

    var hasThumbWheel: Bool { thumbIndex != nil }

    /// The settings as they are kept in the settings file.
    var kept: [String: Any] {
        var values: [String: Any] = ["force": force, "hires": hires]
        if let dpi { values["dpi"] = dpi }
        if hasThumbWheel { values["side"] = side.rawValue }
        if !controls.isEmpty { values["buttons"] = savedActions(actions) }
        return values
    }

    /// Take settings kept in the settings file, where they make sense for this mouse.
    func take(_ kept: [String: Any]) {
        if let value = kept["force"] as? NSNumber {
            let percent = min(max(value.intValue, 0), 100)
            force = tunable ? percent : percent != 0 ? 100 : 0
        }
        if let value = kept["hires"] as? NSNumber {
            hires = value.boolValue
        }
        if let value = kept["dpi"] as? NSNumber, !dpis.isEmpty {
            dpi = dpis.min { abs($0 - value.intValue) < abs($1 - value.intValue) }
        }
        if let value = kept["side"] as? String, let mode = SideMode(rawValue: value) {
            side = mode
        }
        actions = LogiCore.actions(saved: kept["buttons"], for: controls, sideWheel: hasThumbWheel)
    }

    /// What of the settings found on the mouse differs from those on this object, in
    /// words: "DPI 1000 (should be 1500)".
    func differences(from found: (force: Int, hires: Bool, dpi: Int?)) -> [String] {
        var out: [String] = []
        func ratchet(_ force: Int) -> String {
            force == 0 ? "free-spin" : tunable ? "\(force)%" : "ratchet"
        }
        if found.force != force {
            out.append("force \(ratchet(found.force)) (should be \(ratchet(force)))")
        }
        if found.hires != hires {
            out.append("resolution \(found.hires ? "high" : "low") (should be \(hires ? "high" : "low"))")
        }
        if let dpi, found.dpi != dpi {
            out.append("DPI \(found.dpi ?? 0) (should be \(dpi))")
        }
        return out
    }

    /// The mouse has come back from sleep or from being out of reach, and may have
    /// forgotten its settings: read them, and set right what differs.
    private func correct() throws {
        let wrong = differences(from: try state())
        try configure()
        print("# \(dev.name) reconnected; "
              + (wrong.isEmpty ? "its settings were as kept" : "it had \(wrong.joined(separator: ", ")): set right"))
    }

    /// Take the wheel over, with the force, resolution and DPI now set on this object.
    func configure() throws {
        try setMode()
        _ = try dev.call(featureHiResWheel, 2, [wheelMode()])
        if !dpis.isEmpty, let dpi, dpi != 0 {
            _ = try dev.call(featureDPI, 3, [0, UInt8(dpi >> 8), UInt8(dpi & 0xFF)])
        }
        if hasThumbWheel {
            _ = try dev.call(featureThumbWheel, 2, [1, thumbInvert])  // diverted
        }
        for button in controls {
            if let message = divertMessage(button, wanted(button)) {
                _ = try dev.call(featureControls, 3, message)
                diverted[button] = wanted(button)
            }
        }
        held = []
    }

    private func wheelMode() -> UInt8 {
        (savedMode & modeInvert) | modeDivert | (hires ? modeHiRes : 0)
    }

    /// High or low resolution reports. Like setForce, doesn't wait for the reply.
    func setHiRes(_ hires: Bool, now: Double) throws {
        self.hires = hires
        try send(hiResIndex, 2, [wheelMode()], now: now)
    }

    func setDPI(_ dpi: Int, now: Double) throws {
        self.dpi = dpi
        try send(dpiIndex!, 3, [0, UInt8(dpi >> 8), UInt8(dpi & 0xFF)], now: now)
    }

    /// Send a setting without waiting; read() notes the mouse's acknowledgement.
    private func send(_ index: UInt8, _ function: Int, _ params: [UInt8], now: Double) throws {
        sent = now
        let functionByte = try dev.send(index, function, params)
        if !unconfirmed.contains(where: { $0 == (index, functionByte) }) {
            unconfirmed.append((index, functionByte))
        }
    }

    /// True while a setting sent to the mouse hasn't been acknowledged.
    func saving(now: Double) -> Bool {
        if !unconfirmed.isEmpty && now - sent > 1.0 {
            logWarning("warning: \(dev.name) didn't acknowledge a setting")
            unconfirmed.removeAll()
        }
        return !unconfirmed.isEmpty
    }

    var ratchet: Bool { force > 0 }

    private func setMode() throws {
        // The third byte is the force where the mouse can set it; 0 leaves it alone.
        _ = try dev.call(smart, smartSet, [ratchet ? ratcheted : freeSpin, smartShiftOff,
                                           tunable ? UInt8(force) : 0])
    }

    /// 0 = free-spin; 1 to 100 = ratchet on at that force.
    ///
    /// Doesn't wait for the mouse's reply: waiting would mean reading reports until
    /// the reply turns up and throwing away any wheel movement that arrives first.
    /// read() notes the reply.
    func setForce(_ force: Int, now: Double) throws {
        self.force = force
        if force > 0 { ratchetForce = force }
        forceSent = now
        try send(smartIndex, smartSet, [force != 0 ? ratcheted : freeSpin, smartShiftOff,
                                        tunable ? UInt8(force) : 0], now: now)
    }

    func describe() throws -> String {
        let state = try dev.call(smart, smartGet)
        let mode = try dev.call(featureHiResWheel, 1)[0]
        return "wheel=\(state[0] == freeSpin ? "free-spin" : "RATCHET") "
            + "smartshift=\(state[1] == smartShiftOff ? "off" : "threshold \(state[1])") "
            + (tunable ? "force=\(state[2])% " : "")
            + "reports=\(mode & modeDivert != 0 ? "HID++ (diverted)" : "native HID") "
            + "resolution=\(mode & modeHiRes != 0 ? "high" : "low")"
            + ((dpi ?? 0) != 0 ? " dpi=\(dpi!)" : "")
    }

    /// Wait for one report; returns wheel counts, or nil if it wasn't wheel movement.
    ///
    /// Counts are always high-resolution ones: in low resolution the wheel reports
    /// whole notches, which are scaled up.
    func read(timeout: Double) throws -> Int? {
        let r = try dev.handle.read(timeout: timeout)
        // The mouse's reply to a setting sent earlier, or its refusal of one.
        if !unconfirmed.isEmpty && r.count >= 6 && r[1] == dev.index {
            if let at = unconfirmed.firstIndex(where: { $0 == (r[2], r[3]) }) {
                unconfirmed.remove(at: at)
            } else if r[2] == 0xFF, let at = unconfirmed.firstIndex(where: { $0 == (r[3], r[4]) }) {
                unconfirmed.remove(at: at)
                logWarning("warning: \(dev.name) refused a setting (error \(r[5]))")
            }
        }
        // Notifications carry software ID 0 in the low nibble.
        if r.count >= 7 && (r[0] == reportShort || r[0] == reportLong) && r[1] == dev.index
            && r[3] & 0x0F == 0 {
            let feature = r[2], event = r[3] >> 4
            if feature == hiResIndex && event == 0 {
                let counts = Int(Int16(bitPattern: UInt16(r[5]) << 8 | UInt16(r[6])))
                return hires ? counts : counts * multiplier
            }
            if feature == thumbIndex && event == 0 && r.count >= 10 {
                // The side wheel: how far it turned (signed, two bytes), a timestamp
                // (two), whether a turn is under way, then flags, as seen on an MX
                // Master 3S: 2 and 4 while a finger is on the wheel, 8 for a tap. A
                // tap reads 06, then 0C as the finger lifts, then 00.
                thumbCounts += Int(Int16(bitPattern: UInt16(r[4]) << 8 | UInt16(r[5])))
                let tap = r[9] & 0x08 != 0
                if tap && !tapped {
                    presses += [(.tap, true), (.tap, false)]
                }
                tapped = tap
                return nil
            }
            if feature == controlsIndex && event == 0 && r.count >= 12 {
                // The diverted buttons that are down now: up to four control IDs.
                var down: Set<Int> = []
                for at in stride(from: 4, to: 12, by: 2) {
                    let control = Int(r[at]) << 8 | Int(r[at + 1])
                    if control != 0 { down.insert(control) }
                }
                for button in controls {
                    guard let control = button.control else { continue }
                    if down.contains(control) != held.contains(control) {
                        presses.append((button, down.contains(control)))
                    }
                }
                held = down
                return nil
            }
            if feature == hiResIndex && event == 1 && (r[4] & 1 != 0) != ratchet {
                // The mouse says its ratchet is not as it was set here. Long enough
                // after a change made here, that is the button behind the wheel. Sooner,
                // it may be a late answer to one of a run of changes from here.
                if monotonic() - forceSent > 0.5 {
                    buttonRatchet = r[4] & 1 != 0
                } else {
                    resend = true
                }
            } else if feature == wirelessIndex {
                try correct()
            }
        }
        return nil
    }

    /// Hand the wheel's reports back to the OS so it keeps working after we exit.
    ///
    /// Everything else is left in the mouse as it was last set here: the ratchet and
    /// its force, SmartShift, the DPI, and the wheel's resolution.
    func restore() throws {
        _ = try dev.call(featureHiResWheel, 2, [wheelMode() & ~modeDivert])
        if hasThumbWheel {
            _ = try dev.call(featureThumbWheel, 2, [0, thumbInvert])
        }
        for button in controls where diverted[button] == true {
            if let message = divertMessage(button, false) {
                _ = try dev.call(featureControls, 3, message)
            }
        }
    }
}

/// The DPI values a sensor allows, from its reply: 16-bit values ending in a 0, where
/// one of 0xE000 or more is the step from the value before it to the next.
func dpiList(_ raw: [UInt8]) -> [Int] {
    var values: [Int] = []
    var step = 0
    var at = 0
    while at + 1 < raw.count {
        let v = Int(raw[at]) << 8 | Int(raw[at + 1])
        at += 2
        if v == 0 { break }
        if v >= 0xE000 {
            step = v - 0xE000
        } else if step != 0, let last = values.last {
            values += stride(from: last + step, through: v, by: step)
            step = 0
        } else {
            values.append(v)
        }
    }
    return values
}

/// True for a mouse this can drive: a hi-res wheel whose ratchet can be switched.
func usable(_ dev: Device) -> Bool {
    do {
        guard try dev.feature(featureHiResWheel) != nil else { return false }
        if try dev.feature(featureSmartShift) != nil { return true }
        return try dev.feature(featureSmartShiftEnhanced) != nil
    } catch {
        return false
    }
}

/// The first mouse on an opened device that this can drive, and whether anything
/// there answered at all.
func openMouse(_ handle: HIDHandle, _ info: HIDInfo) throws -> (Device?, answered: Bool) {
    var answered = false
    // 0xFF = the device itself (Bluetooth/USB); 1..6 = slots behind a receiver.
    for index: UInt8 in [0xFF, 1, 2, 3, 4, 5, 6] {
        let dev = Device(handle: handle, index: index, name: info.product)
        if try dev.ping(timeout: index == 0xFF ? 1.5 : 0.4) {
            answered = true
            if usable(dev) {
                dev.name = try dev.readName()
                return (dev, true)
            }
            if index == 0xFF { break }
        }
    }
    return (nil, answered)
}
