// Turning wheel counts into scroll events: the event output, the display's
// density, and the scroller between them.

import CoreGraphics
import Foundation

let tick = 1.0 / 120        // emit cadence while scrolling (seconds)
let endTimeout = 0.10       // no wheel input for this long -> gesture ended
let smoothRise = 0.15       // how gradually the smoothing lengthens again as the wheel slows (seconds)
let reversal = 3            // wheel counts the other way that make a change of direction
let snapAt = 0.05           // a page's end lets go of a wheel that can stretch it by no more than this share

public enum Phase: Int {
    case began = 1, changed = 2, ended = 4
}

/// Where scroll events go.
public protocol Poster {
    /// horizontal: scroll sideways, not up and down.
    func post(pixels: Int, phase: Phase, horizontal: Bool)
}

/// Posts trackpad-like scroll events through CoreGraphics.
public final class ScrollPoster: Poster {
    public init() {}

    /// True if this process may post events (Accessibility permission).
    public func allowed() -> Bool {
        CGPreflightPostEventAccess()
    }

    /// Have the system ask the user to allow it. The answer comes later: see allowed().
    public func ask() {
        _ = CGRequestPostEventAccess()
    }

    public func post(pixels: Int, phase: Phase, horizontal: Bool) {
        // The second wheel is the sideways one.
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                  wheelCount: horizontal ? 2 : 1,
                                  wheel1: horizontal ? 0 : Int32(clamping: pixels),
                                  wheel2: horizontal ? Int32(clamping: pixels) : 0, wheel3: 0) else { return }
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 0)
        // Carry held modifiers so cmd/ctrl/shift + scroll keep working.
        event.flags = CGEventSource.flagsState(.combinedSessionState)
        event.post(tap: .cghidEventTap)
    }
}

/// The physical density of a display.
public protocol Density {
    func pointsPerMM() -> Double
}

/// Physical density of the display under the pointer.
public final class Screen: Density {
    static let fallback = 5.0  // points per mm (~127 pt/inch) when a display reports no size

    public init() {}

    /// Scroll events are measured in points, so this is points (not raw pixels).
    public func pointsPerMM() -> Double {
        var display = CGMainDisplayID()
        if let event = CGEvent(source: nil) {
            var found: CGDirectDisplayID = 0
            var count: UInt32 = 0
            if CGGetDisplaysWithPoint(event.location, 1, &found, &count) == .success && count > 0 {
                display = found
            }
        }
        let widthMM = CGDisplayScreenSize(display).width
        guard widthMM > 0 else { return Screen.fallback }
        let density = Double(CGDisplayPixelsWide(display)) / Double(widthMM)
        return density.isFinite && density > 0 ? density : Screen.fallback
    }
}

/// Converts wheel counts into phased pixel scroll events, through the gear.
public final class Scroller {
    private let poster: Poster
    private let screen: Density
    private let mmPerCount: Double  // at ratio 1; the ratio and the smoothing can change while running
    private var pointsPerMM: Double
    private let settings: Settings
    private let sign: Double
    private var pending = 0.0     // pixels accepted but not yet emitted
    public var speed = 0.0        // the wheel's speed now, in counts per second; set by the caller
    public var turning = 0.0      // the same in rotations per second, which the acceleration goes by
    private var away = false      // the wheel last turned away from the hand
    public var look = Look.notAsked  // what is known of where the page is; set by the caller
    /// The end of the page that the wheel is pushing it into, how far (pixels) it has
    /// stretched it past that end, and whether the page has snapped back since.
    /// See wheel().
    private var slowed: (end: PageEnd, pushed: Double, snapped: Bool)?
    private var back = 0          // wheel counts since, running back from that end
    private var backed = 0.0      // and the pixels they came to
    private var lastWheel = 0.0   // when the wheel last turned, passed on or not
    private var heading: PageEnd? // the end the wheel is turning the page towards; nil = it isn't turning
    public var under: Int?        // the window the pointer is over, if that is known; set by the caller
    private var home: Int?        // the window this spin of the wheel scrolls: the one it began over
    /// The pointer has left that window while the wheel spins: which way the wheel
    /// was turning then, and the counts it has turned back since. See stray().
    private var strayed: (up: Bool, back: Int)?
    /// Told what happens at a page's end, in words, if set: for finding out why it
    /// did what it did.
    public var trace: ((String) -> Void)?
    private var traced = Look.notAsked  // the look last told
    private var smooth = 0.0      // the smoothing in effect now (seconds); 0 = not yet worked out
    private var against = 0       // wheel counts now running against what is pending
    private var turned = 0.0      // and the pixels they came to
    private var carry = 0.0       // sub-pixel remainder
    private var active = false    // inside a began..ended gesture
    private var lastInput = 0.0
    public var lastTick = 0.0

    public init(poster: Poster, screen: Density, mmPerCount: Double, settings: Settings, sign: Int) {
        self.poster = poster
        self.screen = screen
        self.mmPerCount = mmPerCount.isFinite && mmPerCount > 0 ? mmPerCount : 0
        let density = screen.pointsPerMM()
        self.pointsPerMM = density.isFinite && density > 0 ? density : Screen.fallback
        self.settings = settings
        self.sign = Double(sign)
    }

    public var busy: Bool { active || pending != 0.0 }

    /// The end of the page the wheel is being slowed at, if it is.
    public var slowedAt: PageEnd? { slowed?.end }

    /// How much of the wheel's turning is passed on now: all of it (1), but for a
    /// wheel stretching a page past its end.
    ///
    /// That is as a rubber band: the further it is stretched, the harder it is to
    /// stretch further. A wheel can hold the page stretched as far as it would have
    /// moved it in a set time (a setting, and longer for a faster wheel: see
    /// General.endStretchSeconds), so a faster wheel stretches it further;
    /// and the nearer the page is to that, the less of the wheel is passed on. The
    /// stretch then nears its most at a rate that is the same for any speed, so the
    /// page is held about as long whether it was hit fast or slowly.
    ///
    /// The wheel is taken to be moving the page no faster than a set speed (another
    /// setting): see geared().
    public var share: Double {
        guard let slowed else { return 1 }
        if slowed.snapped { return 0 }
        let general = settings.general
        let real = pageSpeed(general)
        var speed = real
        if let most = general.endSpeedLimit {
            speed = min(speed, most)
        }
        // How long goes by the wheel's own speed; how far, by what it is taken to be.
        let most = general.endStretchSeconds(at: real) * speed * pointsPerMM  // pixels
        return most > 0 ? max(1 - slowed.pushed / most, 0) : 0
    }

    /// What a wheel stretching a page past its end is geared down by, to move it no
    /// faster than the most it may there (a setting): 1 if it is no faster than that.
    /// The speed is the page's, so after the gear ratio and the acceleration.
    private func geared(_ general: General) -> Double {
        let speed = pageSpeed(general)
        guard let most = general.endSpeedLimit, speed > most else { return 1 }
        return most / speed
    }

    public func wheel(_ counts: Int, now: Double) {
        if !busy {
            // New gesture: the pointer may have moved to a display of another density.
            let density = screen.pointsPerMM()
            pointsPerMM = density.isFinite && density > 0 ? density : Screen.fallback
        }
        let general = settings.general
        let sign = general.invert ? -self.sign : self.sign
        // The acceleration gears the wheel up by its speed as these counts arrive. It
        // comes before the smoothing, which then sees only a wheel turning faster.
        // A wheel pushed away from the hand counts up.
        away = counts > 0
        var pixels = sign * Double(counts) * mmPerCount * general.ratio
            * general.gain(at: turning, away: away) * pointsPerMM
        // A page that is at its end has nowhere to go, and a wheel still spinning that
        // way only holds it pushed past the end for as long as it spins. So from when
        // the page is found at the end the wheel is turning it towards, the wheel
        // stretches it as it would a rubber band (see share). When the wheel can
        // stretch it no further, because it has got there or because it has slowed,
        // the page snaps back: the scroll ends, the page settles, and no more of the
        // wheel is passed on. That lasts until the wheel has been turned back by
        // more than a wobble, or has stopped, or the page is no longer at that end
        // (or no longer says).
        let quiet = now - lastWheel > endTimeout
        lastWheel = now
        if let trace, look != traced {
            traced = look
            trace(String(format: "%.3f look %@", now, "\(look)"))
        }
        if quiet {
            (home, strayed) = (nil, nil)  // a new spin: it scrolls the window it begins over
        }
        stray(up: counts > 0)
        if var gone = strayed {
            // Turned back by more than a wobble: a new spin, for the window the
            // pointer is over now.
            gone.back = (counts > 0) != gone.up ? gone.back + abs(counts) : 0
            strayed = gone
            if gone.back < reversal { return }
            (home, strayed) = (under, nil)
        }
        let towards: PageEnd = pixels > 0 ? .top : .bottom  // up is positive
        if let end = slowed?.end {
            var free = quiet || !general.slowAtEnd
            var why = quiet ? "the wheel had stopped" : "the setting is off"
            switch look {
            case .cantTell:
                if !free { why = "the page no longer says where it is" }
                free = true
            case .at(let ends):
                if !free && !ends.contains(end) { why = "the page left that end" }
                free = free || !ends.contains(end)
            case .notAsked: break
            }
            let share = share
            if !free && towards != end {
                back += abs(counts)
                backed += pixels
                if back >= reversal {
                    // Turned back: those counts are passed on whole, and what was
                    // still owed the old way is dropped. The way back is a scroll
                    // of its own: one that was pushing a page into its end isn't
                    // always let turn round (Finder, at the bottom, doesn't).
                    (free, pixels, why) = (true, backed, "the wheel turned back")
                    (pending, carry) = (0.0, 0.0)
                    if active {
                        poster.post(pixels: 0, phase: .ended, horizontal: false)
                        active = false
                    }
                } else {
                    pixels = 0.0  // held until it is known to be more than a wobble
                }
            } else if !free {
                (back, backed) = (0, 0.0)
                pixels *= share * geared(general)
                slowed?.pushed += abs(pixels)
            }
            if free {
                trace?(String(format: "%.3f let go of the \(end): %@ (stretched %.0f px, snapped: \(slowed?.snapped == true))",
                              now, why, slowed?.pushed ?? 0))
                (slowed, back, backed) = (nil, 0, 0.0)
            } else if share < snapAt {
                if slowed?.snapped == false {
                    trace?(String(format: "%.3f snapped back at the \(end), stretched %.0f px, page speed %.0f mm/s",
                                  now, slowed?.pushed ?? 0, pageSpeed(general)))
                    // Snapped back: the scroll ends now, and what the smoothing
                    // still owed the page is dropped.
                    slowed?.snapped = true
                    (pending, carry) = (0.0, 0.0)
                    if active {
                        poster.post(pixels: 0, phase: .ended, horizontal: false)
                        active = false
                    }
                }
                return
            }
        }
        lastInput = now
        // The wheel has turned round when it has gone a few counts against what the
        // smoothing still owes the page. What is owed is then dropped, so the page turns
        // at once and doesn't first run on the old way. A count or two the wrong way
        // is a wobble of the finger, and must not empty the pool.
        if pixels * pending < 0 {
            against += abs(counts)
            turned += pixels
            if against >= reversal {
                (pending, carry, pixels) = (0.0, 0.0, turned)
                (against, turned) = (0, 0.0)
            }
        } else {
            (against, turned) = (0, 0.0)
        }
        pending += pixels
        heading = towards
        noteEnd(general, now: now)
    }

    /// Note that the page is at the end the wheel is turning it towards: the wheel
    /// stretches it from now.
    private func noteEnd(_ general: General, now: Double) {
        if slowed == nil, general.slowAtEnd, let heading, case .at(let ends) = look,
           ends.contains(heading) {
            (slowed, back, backed) = ((heading, 0.0, false), 0, 0.0)
            trace?(String(format: "%.3f found at the \(heading): stretching, page speed %.0f mm/s", now,
                          pageSpeed(general)))
        }
    }

    /// A wheel that is spinning scrolls the window the pointer was over when it began
    /// to. The system sends each scroll event to whatever the pointer is over then,
    /// so when the pointer leaves that window nothing more is passed on: the scroll
    /// ends, and what the smoothing still owed is dropped. (It can't be paid to the
    /// window it was owed: an event sent to a place on the screen takes the pointer
    /// there.) That lasts until the wheel has stopped or turned back, even if the
    /// pointer is brought back over the window meanwhile.
    private func stray(up: Bool) {
        guard let under else { return }  // not known now: as it was
        guard let home else {
            self.home = under
            return
        }
        if under != home && strayed == nil {
            strayed = (up, 0)
            (pending, carry) = (0.0, 0.0)
            (slowed, back, backed) = (nil, 0, 0.0)
            (against, turned) = (0, 0.0)
            if active {
                poster.post(pixels: 0, phase: .ended, horizontal: false)
                active = false
            }
        }
    }

    public func tick(now: Double) {
        let dt = min(now - lastTick, 0.1)
        lastTick = now
        let general = settings.general
        stray(up: away)
        let idle = now - lastInput > endTimeout
        let smooth = adapt(dt, general)
        // The answer about where the page is comes a moment after the wheel's counts.
        noteEnd(general, now: now)
        let out: Double
        if smooth <= 0 {
            out = pending
        } else if !idle {
            out = pending * (1 - exp(-dt / smooth))
        } else {
            // The wheel has stopped: what the smoothing still owes the page is dropped.
            // Paying it out now would be a jump, and paying it out gradually would
            // keep the page moving after the wheel.
            out = 0.0
        }
        pending -= out
        carry += out
        if !pending.isFinite || !carry.isFinite {
            (pending, carry) = (0.0, 0.0)
        }
        let clamped = min(max(carry, Double(Int32.min)), Double(Int32.max))
        let pixels = Int(clamped)  // towards zero
        carry -= Double(pixels)
        if pixels != 0 {
            poster.post(pixels: pixels, phase: active ? .changed : .began, horizontal: false)
            active = true
        }
        if idle {
            if active {
                poster.post(pixels: 0, phase: .ended, horizontal: false)
            }
            active = false
            pending = 0.0
            carry = 0.0
            heading = nil
            self.smooth = 0.0
        }
        settings.setLive(smoothNow: self.smooth != 0 ? self.smooth : general.smoothSeconds,
                         trailing: abs(pending) / pointsPerMM,
                         gain: idle ? 1 : general.gain(at: turning, away: away),
                         pageSpeed: idle ? 0 : pageSpeed(general))
    }

    /// The smoothing to use now (seconds), which is shorter the faster the wheel.
    ///
    /// The page trails the wheel by its speed x the smoothing. Slow, that is a small
    /// distance and the full smoothing applies. Fast, it would be a long one, which
    /// shows as the page running on when the wheel stops: so the smoothing is cut to
    /// keep the trail within the limit (the trail setting).
    ///
    /// The page's speed is pending / smoothing. When the smoothing shortens, pending
    /// is cut in proportion, so the page's speed carries on as it was: without that,
    /// what was pending would pour out at the new, faster rate. That distance is
    /// given up. When the smoothing lengthens, pending is left alone, so the page
    /// slows at once, as the wheel has; and it lengthens gradually, so a wobble in
    /// the speed reading doesn't make the page dip.
    /// How fast the wheel is moving the page, in mm/s.
    private func pageSpeed(_ s: General) -> Double {
        speed * mmPerCount * s.ratio * s.gain(at: turning, away: away)
    }

    private func adapt(_ dt: Double, _ s: General) -> Double {
        if s.smoothSeconds <= 0 {
            smooth = 0.0
            return 0.0
        }
        var target = s.smoothSeconds
        let pageSpeed = pageSpeed(s)
        if let trail = s.trailLimit, pageSpeed > 0 {
            target = min(target, max(trail / pageSpeed, min(s.floorSeconds, target)))
        }
        if smooth <= 0 {  // a movement just beginning
            smooth = target
        } else if target < smooth {
            pending *= target / smooth
            smooth = target
        } else {
            smooth += (target - smooth) * (1 - exp(-dt / smoothRise))
        }
        return smooth
    }
}
