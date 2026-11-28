// A mouse's wheel: taking it over, its settings, and reading its movement.

import Foundation

// 0x2121 wheel mode bits
let modeDivert: UInt8 = 0x01, modeHiRes: UInt8 = 0x02, modeInvert: UInt8 = 0x04
// 0x2110 wheel modes
let freeSpin: UInt8 = 1, ratcheted: UInt8 = 2
let smartShiftOff: UInt8 = 0xFF  // auto-disengage threshold meaning "never switch"

/// Owns the mouse's wheel configuration for the lifetime of a connection.
final class Wheel {
    let dev: Device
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
    let dpis: [Int]                 // the DPI values the sensor allows; none = can't be set
    var dpi: Int?
    private let dpiIndex: UInt8?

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
        multiplier = Int(caps[0])
        ratchets = Int(caps[2])
        countsPerRotation = multiplier * ratchets
        diameterMM = caps[3] != 0 ? Int(caps[3]) : 24  // 0 = not reported; 24 is the MX Master 3S wheel
        circumferenceMM = Double.pi * Double(diameterMM)
        savedMode = try dev.call(featureHiResWheel, 1)[0]
        // High-resolution reports, or one count per notch: as the mouse has it now.
        hires = savedMode & modeHiRes != 0
        // The ratchet as the mouse has it now: force in percent, 0 = free-spin. A mouse
        // that can't set its force is at 100 when ratcheted.
        let state = try dev.call(smart, smartGet)
        force = state[0] == freeSpin ? 0 : tunable ? (state[2] != 0 ? Int(state[2]) : 100) : 100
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
    }

    /// Take the wheel over, with the force, resolution and DPI now set on this object.
    func configure() throws {
        try setMode()
        _ = try dev.call(featureHiResWheel, 2, [wheelMode()])
        if !dpis.isEmpty, let dpi, dpi != 0 {
            _ = try dev.call(featureDPI, 3, [0, UInt8(dpi >> 8), UInt8(dpi & 0xFF)])
        }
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
            if feature == hiResIndex && event == 1 && (r[4] & 1 != 0) != ratchet
                && monotonic() - forceSent > 0.5 {  // not our own change
                print("wheel mode changed (mode button?); switching back to "
                      + (ratchet ? "ratchet" : "free-spin"))
                try configure()
            } else if feature == wirelessIndex {
                print("mouse reconnected; re-applying wheel configuration")
                try configure()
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
