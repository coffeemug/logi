// What can change while running: the general settings and their file, and each
// connected mouse's own settings.

import Foundation

public let ratioRange = 0.1...5.0       // the least and most the gear ratio may be
public let smoothRange = 0.0...200.0    // likewise the output smoothing (ms)
public let trailRange = 1.0...20.0      // and how far the page may trail the wheel (mm)
public let floorRange = 0.0...30.0      // and the least smoothing the trail limit may cut down to (ms)
public let endStretchRange = 0.0...500.0  // and how far a wheel may stretch a page past its end: as far as it moves it in this long (ms)
public let endSpeedRange = 0.0...3000.0   // and the fastest a wheel is taken to move a page it stretches (mm/s)
public let endRampRange = 0.0...6000.0    // and the page speeds that time may grow between (mm/s)
public let accelRange = 0.0...20.0      // and the wheel speeds the acceleration works between (rotations/s)
public let accelGap = 0.5               // the least there may be between those two speeds
public let gainRange = 1.0...4.0        // and what the acceleration multiplies the gear ratio by at most

/// Whether the scrolling accelerates, and whether the same both ways.
public enum AccelMode: String, CaseIterable, Identifiable {
    case off, same, split

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .off: return "Off"
        case .same: return "Same both ways"
        case .split: return "Per direction"
        }
    }
}

/// How the scrolling accelerates: between which speeds of the wheel, and to what.
public struct Curve: Equatable {
    public var from = 2.0   // the wheel speed at which the acceleration starts (rotations/s)
    public var to = 10.0    // and the one at which it is at its most
    public var gain = 3.0   // what the gear ratio is multiplied by there

    public init() {}

    /// What the gear ratio is multiplied by, for a wheel turning at so many rotations
    /// a second: 1 up to the starting speed, the gain from the top speed on, and
    /// between them an S-shaped curve (smoothstep) from one to the other, level at
    /// both ends.
    public func gain(at speed: Double) -> Double {
        let t = to > from ? min(max((speed - from) / (to - from), 0), 1) : speed >= to ? 1 : 0
        return 1 + (gain - 1) * t * t * (3 - 2 * t)
    }

    /// As saved, under names that begin or end as given.
    func saved(_ names: [String]) -> [String: Any] {
        [names[0]: from, names[1]: to, names[2]: gain]
    }

    /// Take saved values, kept within their limits, and the two speeds in order and apart.
    mutating func take(_ saved: [String: Any], _ names: [String]) {
        func number(_ key: String, _ range: ClosedRange<Double>) -> Double? {
            (saved[key] as? NSNumber).map { min(max($0.doubleValue, range.lowerBound), range.upperBound) }
        }
        if let v = number(names[0], accelRange) { from = v }
        if let v = number(names[1], accelRange) { to = v }
        if let v = number(names[2], gainRange) { gain = v }
        from = min(from, accelRange.upperBound - accelGap)
        to = max(to, from + accelGap)
    }
}

/// The general settings, the same for every mouse, in the units they are saved and
/// shown in.
public struct General: Equatable {
    public var ratio = 1.0      // gear ratio from the wheel's rim to the page
    public var smooth = 12.0    // output smoothing time constant in ms; 0 = off
    public var trail = 4.0      // most the page may trail the wheel, in mm; 0 = no limit
    public var floor = 12.0     // the trail limit never cuts the smoothing below this (ms)
    public var invert = false   // scroll opposite to the system's natural-scrolling setting
    public var slowAtEnd = false  // a wheel pushing a page into its end stretches it as a rubber band, which snaps back
    public var endStretch = 100.0 // by as far as it moves the page in this long, in ms; 0 = not at all
    public var endStretchTo = 100.0  // which grows to this long for a wheel moving the page faster,
    public var endSpeedFrom = 500.0  // from this fast, in mm/s,
    public var endSpeedTo = 1500.0   // to this fast
    public var endSpeed = 1500.0  // and the wheel is taken to move the page no faster than this, in mm/s; -1 = no limit
    public var accel = AccelMode.off  // scrolling acceleration: the faster the wheel, the higher the gear
    public var both = Curve()   // how, when it is the same both ways
    public var away = Curve()   // and when it isn't: for a wheel flicked away from the hand,
    public var toward = Curve() // and for one flicked towards it

    public init() {}

    static let bothNames = ["accelFrom", "accelTo", "gain"]
    static let awayNames = ["awayFrom", "awayTo", "awayGain"]
    static let towardNames = ["towardFrom", "towardTo", "towardGain"]

    /// What the acceleration multiplies the gear ratio by, for a wheel turning at so
    /// many rotations a second, away from the hand or towards it.
    public func gain(at speed: Double, away: Bool = false) -> Double {
        switch accel {
        case .off: return 1
        case .same: return both.gain(at: speed)
        case .split: return (away ? self.away : toward).gain(at: speed)
        }
    }

    var smoothSeconds: Double { smooth / 1000 }
    var floorSeconds: Double { floor / 1000 }
    /// How long a wheel moving the page so fast (mm/s) can stretch it for, in seconds:
    /// the shorter time up to one speed, the longer from the other, and between them
    /// in proportion. The speed is the wheel's own, whatever it is taken to be at most.
    func endStretchSeconds(at speed: Double) -> Double {
        let to = endSpeedTo
        let t = to > endSpeedFrom ? min(max((speed - endSpeedFrom) / (to - endSpeedFrom), 0), 1)
            : speed >= to ? 1 : 0
        return (endStretch + (endStretchTo - endStretch) * t) / 1000
    }
    var endSpeedLimit: Double? { endSpeed >= 0 ? endSpeed : nil }
    var trailLimit: Double? { trail != 0 ? trail : nil }

    /// As saved: by the names used in the settings file.
    var saved: [String: Any] {
        var all: [String: Any] = ["ratio": ratio, "smooth": smooth, "trail": trail, "floor": floor,
                                  "invert": invert, "slow_at_end": slowAtEnd,
                                  "end_stretch": endStretch, "end_stretch_to": endStretchTo,
                                  "end_speed_from": endSpeedFrom, "end_speed_to": endSpeedTo,
                                  "end_speed": endSpeed,
                                  "accel": accel.rawValue]
        all.merge(both.saved(General.bothNames)) { $1 }
        all.merge(away.saved(General.awayNames)) { $1 }
        all.merge(toward.saved(General.towardNames)) { $1 }
        return all
    }

    // What early versions kept under each mouse.
    static let keys: Set<String> = ["ratio", "smooth", "trail", "floor", "invert"]

    /// Take saved values, cleaned up: numbers kept within their limits.
    mutating func take(_ saved: [String: Any]) {
        func number(_ key: String, _ range: ClosedRange<Double>, zero: Bool = false) -> Double? {
            guard let value = saved[key] as? NSNumber else { return nil }
            let v = value.doubleValue
            if zero && v == 0 { return 0 }
            return min(max(v, range.lowerBound), range.upperBound)
        }
        if let v = number("ratio", ratioRange) { ratio = v }
        if let v = number("smooth", smoothRange) { smooth = v }
        if let v = number("trail", trailRange, zero: true) { trail = v }  // 0 = no limit
        if let v = number("floor", floorRange) { floor = v }
        if let v = saved["invert"] as? NSNumber { invert = v.boolValue }
        if let v = saved["slow_at_end"] as? NSNumber { slowAtEnd = v.boolValue }
        if let v = number("end_stretch", endStretchRange) { endStretch = v }
        if let v = saved["end_speed"] as? NSNumber, v.doubleValue < 0 {
            endSpeed = -1  // no limit
        } else if let v = number("end_speed", endSpeedRange) {
            endSpeed = v
        }
        // From before the time grew with the speed: the one time, at any speed.
        endStretchTo = max(number("end_stretch_to", endStretchRange) ?? endStretch, endStretch)
        if let v = number("end_speed_from", endRampRange) { endSpeedFrom = v }
        if let v = number("end_speed_to", endRampRange) { endSpeedTo = v }
        endSpeedTo = max(endSpeedTo, endSpeedFrom)
        if let v = saved["accel"] as? String {
            accel = AccelMode(rawValue: v) ?? .off
        } else if let v = saved["accel"] as? NSNumber {  // from when it was only on or off
            accel = v.boolValue ? .same : .off
        }
        both.take(saved, General.bothNames)
        // The first time the directions are told apart, each starts as both were.
        if saved[General.awayNames[0]] == nil { away = both }
        if saved[General.towardNames[0]] == nil { toward = both }
        away.take(saved, General.awayNames)
        toward.take(saved, General.towardNames)
    }

    /// The saved values that differ from another's.
    public func changes(from other: General) -> [String: Any] {
        let (mine, theirs) = (saved, other.saved)
        return mine.filter { key, value in
            !(value as! NSObject).isEqual(theirs[key] as! NSObject)
        }
    }
}

/// The settings file: {"general": {...}, "mice": {unit ID: {name, force, hires, dpi}}}.
///
/// A mouse forgets its own settings when it sleeps or is switched off, so they are
/// kept here, under the ID that is that one mouse's own, and put back when it
/// connects. path nil = keep nothing (for tests).
public final class Store {
    public static let standard =
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/logi/scroll.json")

    private let path: URL?
    private let lock = NSLock()

    public init(path: URL? = nil) {
        self.path = path
    }

    private func read() -> [String: Any] {
        guard let path, let data = try? Data(contentsOf: path),
              let object = try? JSONSerialization.jsonObject(with: data) else { return [:] }
        return object as? [String: Any] ?? [:]
    }

    /// The saved general settings. A file from before there were general settings
    /// has them under each mouse: the mouse with the most is taken.
    public func general() -> General {
        let data = read()
        var general = General()
        if let saved = data["general"] as? [String: Any] {
            general.take(saved)
            return general
        }
        let mice = (data["mice"] as? [String: Any] ?? [:]).sorted { $0.key < $1.key }
            .compactMap { $0.value as? [String: Any] }
        var best: [String: Any] = [:]
        for mouse in mice {
            let has = mouse.filter { General.keys.contains($0.key) }
            if has.count > best.count { best = has }
        }
        if !best.isEmpty {
            general.take(best)
            save(general.saved)
        }
        return general
    }

    /// Save changes to the general settings.
    public func save(_ changes: [String: Any]) {
        write { data in
            var general = data["general"] as? [String: Any] ?? [:]
            general.merge(changes) { _, new in new }
            data["general"] = general
        }
    }

    /// The settings kept for a mouse, by its ID; nil if it hasn't been seen before.
    public func mouse(_ id: String) -> [String: Any]? {
        (read()["mice"] as? [String: Any])?[id] as? [String: Any]
    }

    /// Save changes to a mouse's settings. Its name is kept with them, for whoever
    /// reads the file.
    public func saveMouse(_ id: String, name: String, _ changes: [String: Any]) {
        write { data in
            var mice = data["mice"] as? [String: Any] ?? [:]
            var mouse = mice[id] as? [String: Any] ?? [:]
            mouse.merge(changes) { _, new in new }
            mouse["name"] = name
            mice[id] = mouse
            data["mice"] = mice
        }
    }

    private func write(_ change: (inout [String: Any]) -> Void) {
        guard let path else { return }
        lock.lock()
        defer { lock.unlock() }
        var data = read()
        change(&data)
        // Entries left by early versions, which kept other things under each mouse's
        // name, have no name of their own inside.
        if let mice = data["mice"] as? [String: Any] {
            let ours = mice.filter { ($0.value as? [String: Any])?["name"] != nil }
            data["mice"] = ours.isEmpty ? nil : ours
        }
        do {
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            var text = try JSONSerialization.data(withJSONObject: data,
                                                  options: [.prettyPrinted, .sortedKeys])
            text.append(0x0A)
            try text.write(to: path, options: .atomic)
        } catch {
            logWarning("warning: could not save settings to \(path.path) (\(error.localizedDescription))")
        }
    }
}

/// One connected mouse: its own settings, which the window changes and the mouse's
/// thread sends to the mouse; and what the mouse can do.
public final class Mouse: @unchecked Sendable {
    public let name: String
    public let id: String      // what its settings are kept under
    public let tunable: Bool   // the force can be set; else the ratchet is on or off
    public let dpis: [Int]     // the DPI values allowed; none = can't be set
    public let hasSideWheel: Bool
    public let buttons: [Button]  // the buttons it has that can be given something to do, as shown
    private let lock = NSLock()
    private var values: Values

    private struct Values {
        var force: Int
        var hires: Bool
        var dpi: Int?
        var side: SideMode
        var actions: [Button: Action]
        var saving = false
    }

    init(_ wheel: Wheel) {
        name = wheel.dev.name
        id = wheel.id
        tunable = wheel.tunable
        dpis = wheel.dpis
        hasSideWheel = wheel.hasThumbWheel
        buttons = wheel.controls
        values = Values(force: wheel.force, hires: wheel.hires, dpi: wheel.dpi, side: wheel.side,
                        actions: wheel.actions)
    }

    /// For tests and previews: a mouse that isn't there.
    public init(name: String, tunable: Bool, dpis: [Int], force: Int, hires: Bool, dpi: Int?,
                side: SideMode? = nil, buttons: [Button] = []) {
        self.name = name
        id = name
        self.tunable = tunable
        self.dpis = dpis
        hasSideWheel = side != nil
        self.buttons = buttons
        values = Values(force: force, hires: hires, dpi: dpi, side: side ?? .scroll,
                        actions: LogiCore.actions(saved: nil, for: buttons, sideWheel: side != nil))
    }

    private func get<T>(_ read: (Values) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return read(values)
    }

    private func set(_ write: (inout Values) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        write(&values)
    }

    /// Percent; 0 = free-spin.
    public var force: Int {
        get { get { $0.force } }
        set { set { $0.force = newValue } }
    }
    /// High-resolution wheel reports.
    public var hires: Bool {
        get { get { $0.hires } }
        set { set { $0.hires = newValue } }
    }
    public var dpi: Int? {
        get { get { $0.dpi } }
        set { set { $0.dpi = newValue } }
    }
    /// What turning the side wheel does.
    public var side: SideMode {
        get { get { $0.side } }
        set { set { $0.side = newValue } }
    }
    /// What each of its buttons does.
    public var actions: [Button: Action] {
        get { get { $0.actions } }
        set { set { $0.actions = newValue } }
    }
    /// The same, as kept in the settings file.
    public var savedButtons: [String: Any] { savedActions(actions) }
    /// A change is on its way to the mouse.
    public var saving: Bool {
        get { get { $0.saving } }
        set { set { $0.saving = newValue } }
    }
}

/// What can change while running. The UI writes, the mice's threads read.
public final class Settings: @unchecked Sendable {
    public let store: Store
    /// Called, on a mouse's thread, when one of its buttons has changed what its
    /// side wheel does. Set before any mouse is driven.
    public var sideSwitched: (@Sendable (SideMode) -> Void)?
    private let lock = NSLock()
    private var current: General
    private var driven: [String: Mouse] = [:]  // the mice being driven now, by name
    private var changes = 0
    // Written by a mouse's thread for the UI:
    private var live: (smoothNow: Double, trailing: Double, gain: Double, pageSpeed: Double)
    private var shown: (figures: Figures, owner: ObjectIdentifier?, name: String?)

    public init(store: Store = Store()) {
        self.store = store
        current = store.general()
        live = (current.smoothSeconds, 0.0, 1.0, 0.0)
        shown = (Figures(), nil, nil)
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    public var general: General {
        get { locked { current } }
        set { locked { current = newValue } }
    }

    /// The mice being driven now, by name, and a number that goes up whenever one
    /// comes or goes.
    public var mice: (version: Int, mice: [String: Mouse]) { locked { (changes, driven) } }
    public var version: Int { locked { changes } }

    /// The smoothing in effect (seconds) and how far the page trails the wheel (mm).
    public var smoothNow: Double { locked { live.smoothNow } }
    public var trailing: Double { locked { live.trailing } }

    /// What the acceleration multiplies the gear ratio by now; 1 when it is off.
    public var gainNow: Double { locked { live.gain } }

    /// How fast the wheel is moving the page now, in mm/s: after the gear ratio and
    /// the acceleration.
    public var pageSpeedNow: Double { locked { live.pageSpeed } }

    func setLive(smoothNow: Double, trailing: Double, gain: Double, pageSpeed: Double) {
        locked { live = (smoothNow, trailing, gain, pageSpeed) }
    }

    /// Figures for the mouse that last scrolled, and its name.
    public var figures: Figures { locked { shown.figures } }
    public var active: String? { locked { shown.name } }

    /// A mouse's thread reports its figures: they are shown from when its wheel
    /// moves (scrolled), until another mouse's does.
    func report(_ stats: Stats, mouse: Mouse, scrolled: Bool) {
        locked {
            if scrolled {
                shown.owner = ObjectIdentifier(stats)
                shown.name = mouse.name
            }
            if shown.owner == ObjectIdentifier(stats) {
                shown.figures = stats.figures
            }
        }
    }

    /// A mouse has been connected: note its settings and list it. nil if a mouse of
    /// that name is being driven already.
    func attach(_ wheel: Wheel) -> Mouse? {
        locked {
            let name = wheel.dev.name
            if driven[name] != nil { return nil }
            let mouse = Mouse(wheel)
            driven[name] = mouse
            changes += 1
            return mouse
        }
    }

    func detach(_ mouse: Mouse) {
        locked {
            if driven[mouse.name] === mouse {
                driven[mouse.name] = nil
                changes += 1
            }
        }
    }

    /// For tests and previews: list a mouse that isn't there.
    public func attach(_ mouse: Mouse) {
        locked {
            driven[mouse.name] = mouse
            changes += 1
        }
    }
}
