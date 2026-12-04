// The controller: finds mice as they come and go, and drives each one's wheel on a
// thread of its own.

import Foundation

let forcePause = 0.03      // a settings command is sent to a mouse at most this often (seconds)
let scanEvery = 2.0        // how often to look for mice that have turned up (seconds)
let retrySilent = 3.0      // when to try a device again that was silent or lost (seconds)
let retryUnusable = 60.0   // and one that answered but has no wheel this can drive

/// The work done for each report read from a wheel, or each time none came: keeps
/// the wheel's speed, and runs the scroller.
public final class Pump {
    public let stats: Stats
    private let scroller: Scroller
    private let countsPerRotation: Double

    /// True while a scroll is under way.
    public var busy: Bool { scroller.busy }

    /// What is known of where the page is: the scroller goes by it.
    public var under: Int? {
        get { scroller.under }
        set { scroller.under = newValue }
    }

    public var look: Look {
        get { scroller.look }
        set { scroller.look = newValue }
    }

    public init(scroller: Scroller, countsPerRotation: Int) {
        self.scroller = scroller
        self.countsPerRotation = Double(countsPerRotation)
        stats = Stats(countsPerRotation: countsPerRotation)
    }

    /// How long to wait for the next report: briefly while scrolling, so the scroller
    /// keeps its cadence.
    public var wait: Double { scroller.busy ? 0.004 : 0.1 }

    /// counts: the wheel movement just read, if any.
    public func step(_ counts: Int?, now: Double) {
        stats.update(counts, now: now)
        // The speed the smoothing goes by: the steady reading, unless the quick one says
        // the wheel is already going much faster (the start of a flick, which the
        // steady reading is slow to see).
        let fast = stats.quick > quickMargin * stats.speed ? stats.quick : stats.speed
        scroller.speed = fast * countsPerRotation
        scroller.turning = fast
        if let counts, counts != 0 {
            if !scroller.busy {
                scroller.lastTick = now
            }
            scroller.wheel(counts, now: now)
        }
        if scroller.busy && now - scroller.lastTick >= tick {
            scroller.tick(now: now)
        }
    }
}

/// Lets threads be told to stop, and wait to be.
final class StopFlag: @unchecked Sendable {
    private let condition = NSCondition()
    private var stopped = false

    var isSet: Bool {
        condition.lock()
        defer { condition.unlock() }
        return stopped
    }

    func set() {
        condition.lock()
        stopped = true
        condition.broadcast()
        condition.unlock()
    }

    /// Wait until told to stop, or for so many seconds.
    func wait(_ seconds: Double) {
        let until = Date(timeIntervalSinceNow: seconds)
        condition.lock()
        while !stopped && condition.wait(until: until) {}
        condition.unlock()
    }
}

/// Drives every usable mouse, as they come and go, from start() until shutdown().
public final class Controller: @unchecked Sendable {
    public let settings: Settings
    private let poster: Poster
    private let screen: Density
    private let sideOutput: SideOutput
    private let keys: KeyOutput
    private let edges: EdgeWatcher
    private let windows: WindowWatcher
    private let stop = StopFlag()
    private let lock = NSLock()
    private var driving: Set<UInt64> = []   // devices with a thread now
    private var retry: [UInt64: Double] = [:]  // by device: not to be tried again before this time
    private let threads = DispatchGroup()

    public init(settings: Settings, poster: Poster, screen: Density = Screen(),
                sideOutput: SideOutput = SystemSideOutput(), probe: PageProbe = AXPageProbe(),
                windowProbe: WindowProbe = CGWindowProbe(),
                keys: KeyOutput = SystemKeys()) {
        self.keys = keys
        self.settings = settings
        self.poster = poster
        self.screen = screen
        self.sideOutput = sideOutput
        edges = EdgeWatcher(probe: probe)
        windows = WindowWatcher(probe: windowProbe)
    }

    public func start() {
        edges.start()
        windows.start()
        threads.enter()
        Thread { [self] in
            control()
            threads.leave()
        }.start()
    }

    /// Stop, and wait a while for the wheels to be handed back.
    public func shutdown() {
        stop.set()
        edges.stop()
        windows.stop()
        _ = threads.wait(timeout: .now() + 5)
    }

    private func control() {
        let natural = systemNaturalScrolling()  // the invert setting turns it round
        let sign = natural ? -1 : 1
        print("# system scrolling is \(natural ? "natural" : "traditional")")
        while !stop.isSet {
            let now = monotonic()
            for info in enumerateHIDPP() {
                lock.lock()
                let skip = driving.contains(info.id) || (retry[info.id] ?? 0) > now
                if !skip {
                    driving.insert(info.id)
                    retry[info.id] = now + retrySilent
                }
                lock.unlock()
                if skip { continue }
                threads.enter()
                Thread { [self] in
                    drive(info, sign: sign)
                    lock.lock()
                    driving.remove(info.id)
                    lock.unlock()
                    threads.leave()
                }.start()
            }
            stop.wait(scanEvery)
        }
    }

    private func retryLater(_ id: UInt64) {
        lock.lock()
        retry[id] = monotonic() + retryUnusable
        lock.unlock()
    }

    /// One device's thread: if it is a mouse this can drive, drive it until stopped or
    /// it goes away.
    private func drive(_ info: HIDInfo, sign: Int) {
        guard let handle = try? HIDHandle(id: info.id) else { return }
        defer { handle.close() }
        var mouse: Mouse?
        defer {
            if let mouse { settings.detach(mouse) }
        }
        do {
            let (found, answered) = try openMouse(handle, info)
            guard let dev = found else {
                if answered { retryLater(info.id) }  // not a mouse for this
                return
            }
            let wheel = try Wheel(dev)
            // A mouse forgets its settings when it sleeps or is switched off. So what
            // it has now is set right by what is kept for it; a mouse not seen before
            // has what it has now kept.
            let had = (force: wheel.force, hires: wheel.hires, dpi: wheel.dpi)
            let kept = settings.store.mouse(wheel.id)
            if let kept {
                wheel.take(kept)
            }
            mouse = settings.attach(wheel)
            guard let mouse else {
                retryLater(info.id)  // that mouse is being driven already
                return
            }
            if kept == nil {
                settings.store.saveMouse(wheel.id, name: dev.name, wheel.kept)
            }
            let wrong = wheel.differences(from: had)
            try wheel.configure()
            if !wrong.isEmpty {
                print("# \(dev.name): it had \(wrong.joined(separator: ", ")): set right")
            }
            print("# \(dev.name): \(try wheel.describe())"
                  + (wheel.tunable ? "" : "; this mouse's ratchet is only on or off"))
            print("# \(dev.name): \(wheel.multiplier) counts/notch x \(wheel.ratchets) notches = "
                  + "\(wheel.countsPerRotation) counts/rotation; wheel \(wheel.diameterMM) mm "
                  + String(format: "across, %.1f mm around", wheel.circumferenceMM))
            let scroller = Scroller(poster: poster, screen: screen,
                                    mmPerCount: wheel.circumferenceMM / Double(wheel.countsPerRotation),
                                    settings: settings, sign: sign)
            let side = wheel.hasThumbWheel
                ? SideWheel(output: sideOutput, poster: poster, screen: screen, settings: settings,
                            sign: sign, perTurn: wheel.thumbPerTurn,
                            diameterMM: wheel.sideDiameterMM) : nil
            if ProcessInfo.processInfo.environment["LOGI_TRACE"] != nil {
                scroller.trace = { print("# edge: \($0)") }
            }
            try pump(wheel, scroller, mouse, side)
            release(wheel)  // stopped: hand the wheel back
        } catch {
            if let mouse {
                print("lost \(mouse.name) (\(error))")
            }
        }
    }

    /// Read wheel notifications and emit scroll events until stopped or the device
    /// goes away.
    private func pump(_ wheel: Wheel, _ scroller: Scroller, _ mouse: Mouse,
                      _ side: SideWheel?) throws {
        let pump = Pump(scroller: scroller, countsPerRotation: wheel.countsPerRotation)
        while !stop.isSet {
            let counts = try wheel.read(timeout: side?.busy == true ? 0.004 : pump.wait)
            let now = monotonic()
            // The side wheel: turning it does what its mode says.
            if let side {
                side.step(wheel.thumbCounts, mode: mouse.side, now: now)
                wheel.thumbCounts = 0
            }
            // The button behind the wheel turns the ratchet on and off. The setting
            // follows, and is kept, as if it had been changed in the window; sending
            // it to the mouse, below, also puts the force and SmartShift back as they
            // should be.
            if let engaged = wheel.buttonRatchet {
                wheel.buttonRatchet = nil
                mouse.force = engaged ? wheel.ratchetForce : 0
                settings.store.saveMouse(mouse.id, name: mouse.name, ["force": mouse.force])
                print("# \(mouse.name): button pressed, ratchet \(engaged ? "on" : "off")")
            }
            // The other buttons: each does what it has been given to.
            for press in wheel.presses {
                switch mouse.actions[press.button] ?? press.button.usual {
                case .own, .nothing:
                    break
                case .ratchet:
                    if press.down {
                        mouse.force = mouse.force > 0 ? 0 : wheel.ratchetForce
                        settings.store.saveMouse(mouse.id, name: mouse.name, ["force": mouse.force])
                    }
                case .side:
                    if press.down {
                        let modes = SideMode.allCases
                        mouse.side = modes[((modes.firstIndex(of: mouse.side) ?? 0) + 1) % modes.count]
                        settings.store.saveMouse(mouse.id, name: mouse.name, ["side": mouse.side.rawValue])
                        print("# \(mouse.name): side wheel is now \(mouse.side.rawValue)")
                        settings.sideSwitched?(mouse.side)
                    }
                case .shortcut(let shortcut):
                    keys.key(shortcut, down: press.down)
                }
            }
            wheel.presses = []
            // The window's controls: pass a new setting on to the mouse, one at a time
            // and not on every pixel of a drag.
            let (force, hires, dpi) = (mouse.force, mouse.hires, mouse.dpi)
            wheel.actions = mouse.actions
            if now - wheel.sent >= forcePause {
                if wheel.resend && now - wheel.forceSent > 0.5 {
                    wheel.resend = false
                    try wheel.setForce(wheel.force, now: now)
                } else if force != wheel.force {
                    try wheel.setForce(force, now: now)
                } else if hires != wheel.hires {
                    try wheel.setHiRes(hires, now: now)
                } else if dpi != wheel.dpi, let dpi, dpi != 0 {
                    try wheel.setDPI(dpi, now: now)
                } else if let button = wheel.misdirected {
                    try wheel.direct(button, now: now)
                }
            }
            mouse.saving = wheel.saving(now: now)
                || (mouse.force, mouse.hires, mouse.dpi) != (wheel.force, wheel.hires, wheel.dpi)
                || wheel.misdirected != nil
            // Where the page is, for slowing the wheel at its ends: asked for while
            // the wheel turns.
            if settings.general.slowAtEnd {
                if (counts ?? 0) != 0 {
                    edges.touch(now: now)
                }
                pump.look = edges.look(now: now)
            } else {
                pump.look = .notAsked
            }
            // The window the pointer is over: a spinning wheel scrolls only the one
            // it began in.
            if (counts ?? 0) != 0 {
                windows.touch(now: now)
            }
            pump.under = windows.window(now: now)
            pump.step(counts, now: now)
            // The window shows the mouse that last scrolled.
            settings.report(pump.stats, mouse: mouse, scrolled: (counts ?? 0) != 0)
        }
    }

    /// Hand the wheel's reports back to the OS.
    private func release(_ wheel: Wheel) {
        do {
            try wheel.restore()
            print("# \(wheel.dev.name) handed back: \(try wheel.describe())")
        } catch {
            logWarning("warning: could not hand back \(wheel.dev.name)'s wheel (\(error)). Power-cycle "
                 + "the mouse if the wheel is unresponsive.")
        }
    }
}

/// True if the system scrolls "naturally" (content follows the fingers).
public func systemNaturalScrolling() -> Bool {
    // Unset means natural (the macOS default).
    (UserDefaults.standard.object(forKey: "com.apple.swipescrolldirection") as? NSNumber)?.boolValue ?? true
}

/// True if Logi Options+ is running: it also takes the wheel over.
public func optionsPlusRunning() -> Bool {
    // Match the agent binary itself: the updater daemon lives inside the agent's
    // .app bundle, so a looser pattern matches its path too.
    let pgrep = Process()
    pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    pgrep.arguments = ["-q", "-f", "MacOS/logioptionsplus_agent"]
    do {
        try pgrep.run()
    } catch {
        return false
    }
    pgrep.waitUntilExit()
    return pgrep.terminationStatus == 0
}
