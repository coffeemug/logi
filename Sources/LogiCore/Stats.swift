// The wheel's speed, and figures about its movement for the window.

import Foundation

let speedWindow = 0.15     // the wheel's speed is measured over about this long (seconds)
let bunch = 0.003          // reports closer together than this arrived as one radio packet
let quickWindow = 0.04     // a quick reading of the wheel's speed looks back this far (seconds)
let quickMargin = 1.3      // and is believed over the steady one when it is this many times it
let movementGap = 0.3      // silence this long separates one wheel movement from the next (seconds)
let movementMin = 0.05     // a movement shorter than this many rotations isn't worth showing

/// Mean signed wheel speed (counts/s) over roughly (t0, t1].
///
/// samples: (time, counts) pairs, oldest first.
///
/// The radio delivers reports in packets: often two or three reports land at the
/// same instant, then nothing for 15-30 ms. A fixed window catches a varying
/// number of packets, so its count jumps about even when the wheel is steady.
/// So reports are first merged into packets, and the window's edges are snapped
/// to packet times: the speed is the counts delivered after the packet at the
/// start edge, up to the packet at the end edge, divided by the time between
/// those two packets. Each packet's counts cover exactly the time since the
/// previous packet, so this is exact however the reports were bunched.
func speedBetween(_ samples: [(time: Double, counts: Int)], _ t0: Double, _ t1: Double) -> Double {
    var groups: [(time: Double, counts: Int)] = []
    for (t, c) in samples {
        if t > t1 { break }
        if t <= t0 - 0.1 { continue }  // too old to anchor the start edge
        if let last = groups.last, t - last.time < bunch {
            groups[groups.count - 1].counts += c
        } else {
            groups.append((t, c))
        }
    }
    // Start edge: the last packet at or before t0, else the first one after it.
    var a = 0
    for (i, g) in groups.enumerated() where g.time <= t0 {
        a = i
    }
    let b = groups.count - 1
    if b > a {
        let start = groups[a].time
        var end = groups[b].time
        // Packets stop when the wheel does: count a long trailing silence as time.
        if t1 - end > 2 * (end - start) / Double(b - a) + 0.01 {
            end = t1
        }
        if end - start >= 0.012 {
            return Double(groups[(a + 1)...].reduce(0) { $0 + $1.counts }) / (end - start)
        }
    }
    return Double(groups.reduce(0) { $1.time > t0 ? $0 + $1.counts : $0 }) / (t1 - t0)
}

/// What the window shows of a wheel's movement. Speeds in rotations/s.
public struct Figures {
    public var speed = 0.0     // now
    // The last movement: its fastest speed, distance and duration.
    public var peak = 0.0
    public var rotations = 0.0
    public var seconds = 0.0

    public init() {}
}

/// Figures about the wheel's movement. Speeds in rotations/s.
public final class Stats {
    private let countsPerRotation: Double
    private var recent: [(time: Double, counts: Int)] = []  // the last half second
    public private(set) var figures = Figures()  // the speed now, and the movement on show
    public private(set) var quick = 0.0  // the speed now, read over a much shorter time: prompt but jumpy
    // The movement under way. It goes on show only once it is long enough: a
    // resting wheel now and then reports a count or two (settling, a nudge of
    // the mouse), and that shouldn't wipe the figures of the last real movement.
    private var nowPeak = 0.0, nowRotations = 0.0
    private var began = 0.0, last = 0.0

    public init(countsPerRotation: Int) {
        self.countsPerRotation = Double(max(countsPerRotation, 1))
    }

    public var speed: Double { figures.speed }

    public func update(_ counts: Int?, now: Double) {
        if let counts, counts != 0 {
            if now - last > movementGap {  // a new movement
                (began, nowPeak, nowRotations) = (now, 0.0, 0.0)
            }
            last = now
            nowRotations += Double(abs(counts)) / countsPerRotation
            recent.append((now, counts))
        }
        while let first = recent.first, first.time <= now - 0.5 {
            recent.removeFirst()
        }
        figures.speed = abs(speedBetween(recent, now - speedWindow, now)) / countsPerRotation
        quick = abs(speedBetween(recent, now - quickWindow, now)) / countsPerRotation
        if now - last <= movementGap {
            nowPeak = max(nowPeak, figures.speed)
            if nowRotations >= movementMin {
                (figures.peak, figures.rotations) = (nowPeak, nowRotations)
                figures.seconds = last - began
            }
        }
    }
}
