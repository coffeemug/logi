// The side wheel, on a mouse that has one: what turning it does.

import AppKit

public let sideRatio = 1.0     // the side wheel's gear ratio for scrolling, from its rim to the page
public let sideSmooth = 0.1    // its smoothing time (seconds)
public let sideStep = 3        // its counts of smoothed turning to a step of the volume or brightness

/// What turning the side wheel does.
public enum SideMode: String, CaseIterable, Identifiable, Sendable {
    case scroll, volume, brightness

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .scroll: return "Scroll"
        case .volume: return "Volume"
        case .brightness: return "Brightness"
        }
    }
}

/// The keys of a keyboard's media row that the side wheel presses.
public enum MediaKey: Int {
    case volumeUp = 0, volumeDown = 1, brightnessUp = 2, brightnessDown = 3
}

/// Where the side wheel's volume and brightness go.
public protocol SideOutput {
    func key(_ key: MediaKey)
}

/// Sends them to the system, as a keyboard would.
public final class SystemSideOutput: SideOutput {
    public init() {}

    /// A press of a media key, held with option and shift: those make the step a
    /// quarter of the usual one. The system shows its own volume or brightness
    /// display, as for the real key.
    ///
    /// But for the brightness with a monitor plugged in: those keys change the
    /// laptop's own display, so the monitor's brightness is set directly.
    public func key(_ key: MediaKey) {
        if key == .brightnessUp || key == .brightnessDown, let monitor = MonitorBrightness.monitor(),
           MonitorBrightness.step(monitor, up: key == .brightnessUp) {
            return
        }
        for down in [true, false] {
            for event in SystemSideOutput.keyEvents(key, down: down) {
                event.post(tap: .cghidEventTap)
            }
        }
    }

    static func keyEvents(_ key: MediaKey, down: Bool) -> [CGEvent] {
        let state = down ? 0xA : 0xB
        let flags = NSEvent.ModifierFlags(rawValue: UInt(state << 8)).union([.option, .shift])
        let event = NSEvent.otherEvent(
            with: .systemDefined, location: .zero, modifierFlags: flags, timestamp: 0,
            windowNumber: 0, context: nil, subtype: 8,  // a media key
            data1: (key.rawValue << 16) | (state << 8), data2: -1)
        return event?.cgEvent.map { [$0] } ?? []
    }
}

/// Turns the side wheel's movement into what its mode says: sideways scrolling, or
/// steps of the volume or the brightness.
///
/// Whatever the mode, the movement is smoothed first: the counts read go into a
/// pool, and a fixed share of the pool is paid out each tick, so that the wheel's
/// speed is averaged over the smoothing time. The time is constant; nothing here
/// shortens it with speed, as is done for the main wheel. As there, what is still
/// in the pool when the wheel stops or turns round is dropped.
public final class SideWheel {
    private let output: SideOutput
    private let poster: Poster
    private let screen: Density
    private let settings: Settings
    private let sign: Double
    private let mmPerCount: Double  // at ratio 1
    private let ratio: Double
    private let smooth: Double
    private let perStep: Double
    private var pointsPerMM = 0.0
    private var mode = SideMode.scroll
    private var pending = 0.0     // counts read and not yet paid out
    private var against = 0       // counts now running against what is pending
    private var turned = 0        // and their sum
    private var carry = 0.0       // scrolling: the sub-pixel remainder
    private var active = false    // scrolling: inside a began..ended gesture
    private var stepCounts = 0.0  // turning not yet enough for a step of the volume or brightness
    private var lastInput = 0.0
    private var lastTick = 0.0

    /// perTurn: the wheel's counts in a full turn. diameterMM: its diameter. The gear
    /// ratio, the smoothing time and the counts to a step are fixed; tests set others.
    public init(output: SideOutput, poster: Poster, screen: Density, settings: Settings,
                sign: Int, perTurn: Int, diameterMM: Double,
                ratio: Double = sideRatio, smooth: Double = sideSmooth, perStep: Int = sideStep) {
        self.ratio = ratio
        self.smooth = smooth
        self.perStep = Double(perStep)
        self.output = output
        self.poster = poster
        self.screen = screen
        self.settings = settings
        self.sign = Double(sign)
        mmPerCount = Double.pi * diameterMM / Double(perTurn)
    }

    /// True while something is under way that step() must be called often for.
    public var busy: Bool { active || pending != 0 }

    /// counts: how far the wheel turned since the last call, or 0.
    public func step(_ counts: Int, mode: SideMode, now: Double) {
        if mode != self.mode {
            finish()
            self.mode = mode
        }
        if counts != 0 {
            if !busy {
                lastTick = now
                // The pointer may have moved to a display of another density.
                pointsPerMM = screen.pointsPerMM()
            }
            lastInput = now
            var counts = counts
            // Turned round, by more than a wobble of the thumb: what is owed the old
            // way is dropped.
            if Double(counts) * pending < 0 {
                against += abs(counts)
                turned += counts
                if against >= reversal {
                    (pending, carry, stepCounts, counts) = (0, 0, 0, turned)
                    (against, turned) = (0, 0)
                }
            } else {
                (against, turned) = (0, 0)
            }
            pending += Double(counts)
        }
        guard busy, now - lastTick >= tick else { return }
        let dt = min(now - lastTick, 0.1)
        lastTick = now
        let idle = now - lastInput > endTimeout
        let out = smooth <= 0 ? pending : idle ? 0 : pending * (1 - exp(-dt / smooth))
        pending -= out
        deliver(out)
        if idle {
            finish()  // the wheel has stopped: what is still owed is dropped
        }
    }

    /// Pass smoothed turning on to what the mode says.
    private func deliver(_ counts: Double) {
        switch mode {
        case .scroll:
            let sign = settings.general.invert ? -self.sign : self.sign
            carry += sign * counts * mmPerCount * ratio * pointsPerMM
            let pixels = Int(carry)  // towards zero
            carry -= Double(pixels)
            if pixels != 0 {
                poster.post(pixels: pixels, phase: active ? .changed : .began, horizontal: true)
                active = true
            }
        case .volume, .brightness:
            // Clockwise, which the wheel counts as negative, is up.
            stepCounts -= counts
            while abs(stepCounts) >= perStep {
                let up = stepCounts > 0
                stepCounts -= up ? perStep : -perStep
                output.key(mode == .volume ? (up ? .volumeUp : .volumeDown)
                                           : (up ? .brightnessUp : .brightnessDown))
            }
        }
    }

    /// End what is under way, dropping what is owed.
    private func finish() {
        if active {
            poster.post(pixels: 0, phase: .ended, horizontal: true)
        }
        active = false
        (pending, carry, stepCounts) = (0, 0, 0)
        (against, turned) = (0, 0)
    }
}
