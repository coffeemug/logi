import XCTest
@testable import LogiCore

/// Resources/replay.json holds a wheel trace recorded from a real mouse, and what the
/// Python controller this was ported from posted for it under several settings. The
/// port must post exactly the same.
final class ReplayTests: XCTestCase {
    final class Recorder: Poster {
        var now = 0.0
        var posts: [(time: Double, pixels: Int, phase: Int)] = []

        func post(pixels: Int, phase: Phase, horizontal: Bool) {
            posts.append((now, pixels, phase.rawValue))
        }
    }

    struct Fixed: Density {
        let density: Double
        func pointsPerMM() -> Double { density }
    }

    func testPostsWhatThePythonControllerPosted() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "replay", withExtension: "json",
                                                  subdirectory: "Resources"))
        let data = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let trace = try XCTUnwrap(data["trace"] as? [[Double]]).map { (time: $0[0], counts: Int($0[1])) }
        let cases = try XCTUnwrap(data["cases"] as? [[String: Any]])
        XCTAssertEqual(cases.count, 4)

        for (number, expected) in cases.enumerated() {
            let settings = Settings()
            var general = General()
            general.take(try XCTUnwrap(expected["general"] as? [String: Any]))
            settings.general = general
            let recorder = Recorder()
            let scroller = Scroller(poster: recorder,
                                    screen: Fixed(density: data["points_per_mm"] as! Double),
                                    mmPerCount: data["mm_per_count"] as! Double,
                                    settings: settings, sign: data["sign"] as! Int)
            let pump = Pump(scroller: scroller, countsPerRotation: data["counts_per_rotation"] as! Int)

            // Time passes as it did for the Python run: each read returns at the next
            // report if that is within the wait, else when the wait is up.
            var now = 0.0
            var next = 0
            var done = false
            while !done {
                let end = now + pump.wait
                var counts: Int? = nil
                if next < trace.count && trace[next].time <= end {
                    now = max(now, trace[next].time)
                    counts = trace[next].counts
                    next += 1
                } else {
                    now = end
                    done = next >= trace.count && now > trace[trace.count - 1].time + 1
                }
                recorder.now = now
                pump.step(counts, now: now)
            }

            let posts = try XCTUnwrap(expected["posts"] as? [[Double]])
            XCTAssertEqual(recorder.posts.count, posts.count, "case \(number): number of posts")
            for (mine, theirs) in zip(recorder.posts, posts) {
                guard abs(mine.time - theirs[0]) < 1e-9, mine.pixels == Int(theirs[1]),
                      mine.phase == Int(theirs[2]) else {
                    XCTFail("case \(number): posted \(mine), the Python controller \(theirs)")
                    break
                }
            }
            let figures = try XCTUnwrap(expected["figures"] as? [Double])
            XCTAssertEqual(pump.stats.figures.peak, figures[0], accuracy: 1e-9, "case \(number): peak")
            XCTAssertEqual(pump.stats.figures.rotations, figures[1], accuracy: 1e-9)
            XCTAssertEqual(pump.stats.figures.seconds, figures[2], accuracy: 1e-9)
        }
    }

    /// A page found at the end the wheel is turning it towards is stretched as a
    /// rubber band: less and less of the wheel is passed on the further it is
    /// stretched, up to what a wheel of that speed can hold; then it snaps back, and
    /// no more is passed on until the wheel is turned back, or stops, or the page is
    /// no longer at that end.
    func testARubberBandAtTheEndOfAPage() {
        let settings = Settings()
        var general = General()
        (general.smooth, general.slowAtEnd, general.endStretch) = (0, true, 100)
        settings.general = general
        let recorder = Recorder()
        // 1 count = 1 pixel, and a wheel counting up moves the page up.
        let scroller = Scroller(poster: recorder, screen: Fixed(density: 5), mmPerCount: 0.2,
                                settings: settings, sign: 1)
        var now = 0.0
        /// The wheel turns so many counts every 10 ms, so many times.
        func turn(_ counts: Int, times: Int) {
            for _ in 0..<times {
                now += 0.01
                recorder.now = now
                if counts != 0 {
                    scroller.speed = Double(abs(counts)) * 100  // counts a second
                    scroller.wheel(counts, now: now)
                }
                if scroller.busy { scroller.tick(now: now) }
            }
        }
        func total() -> Int { recorder.posts.reduce(0) { $0 + $1.pixels } }
        func phases() -> [Int] { recorder.posts.map(\.phase).filter { $0 != 2 } }

        // Mid-page: everything is passed on.
        scroller.look = .at([])
        turn(10, times: 50)
        turn(0, times: 30)
        XCTAssertEqual(total(), 500)
        XCTAssertNil(scroller.slowedAt)
        XCTAssertEqual(scroller.share, 1)
        XCTAssertEqual(phases(), [1, 4])

        // At the top, turning up at 1000 pixels a second, which can hold the page
        // stretched by the 100 pixels it moves it in 100 ms: after the counts that
        // found it there, the page is stretched nearly that far, by less and less,
        // and then snaps back, with the wheel still turning. A wheel four times as
        // fast stretches it four times as far, and it snaps back as soon.
        scroller.look = .at([.top])
        var held: [Double] = []
        for counts in [10, 40] {
            recorder.posts = []
            let from = now
            turn(counts, times: 5)
            XCTAssertEqual(scroller.slowedAt, .top)
            XCTAssertTrue((0.5...0.75).contains(scroller.share), "\(scroller.share)")
            let early = total()
            turn(counts, times: 195)
            XCTAssertEqual(scroller.share, 0)
            XCTAssertTrue((counts * 93 / 10 + counts...counts * 10 + counts).contains(total()),  // 95% of it
                          "\(counts): \(total())")
            XCTAssertGreaterThan(early - counts, (total() - counts) / 4)  // most of it early
            XCTAssertEqual(phases(), [1, 4])
            held.append(recorder.posts.last!.time - from)
            turn(0, times: 20)
        }
        XCTAssertEqual(held[0], 0.3, accuracy: 0.05)  // and with no waiting to see the wheel stop
        XCTAssertEqual(held[1], held[0], accuracy: 0.011)

        // The fastest a wheel is taken to move the page there, 100 mm/s, which is
        // 500 pixels a second: the wheel at 4000 stretches it as one at 500 would,
        // by 50 pixels, and it snaps back as soon.
        general.endSpeed = 100
        settings.general = general
        recorder.posts = []
        let capped = now
        turn(40, times: 200)
        XCTAssertTrue((40 + 46...40 + 50).contains(total()), "\(total())")
        XCTAssertEqual(recorder.posts.last!.time - capped, held[0], accuracy: 0.011)
        turn(0, times: 20)
        // The time grows with the speed: 100 ms up to 100 mm/s (500 pixels a second),
        // 300 ms from 300 mm/s (1500), and between them in proportion. A wheel at 500
        // stretches the page by 50 pixels, one at 1000 by the 200 it moves in 200 ms,
        // and one at 4000 by the 1200 it moves in 300. With the wheel taken to move
        // it no faster than 1000 a second, that one stretches it by 300: the time is
        // by its own speed, and how far by the most it may be.
        (general.endStretchTo, general.endSpeedFrom, general.endSpeedTo) = (300, 100, 300)
        settings.general = general
        for (counts, most, cap) in [(5, 50, -1.0), (10, 200, -1), (40, 1200, -1), (40, 300, 200)] {
            general.endSpeed = cap
            settings.general = general
            recorder.posts = []
            turn(counts, times: 400)
            XCTAssertEqual(scroller.share, 0)
            XCTAssertTrue((most * 93 / 100...most).contains(total() - counts), "\(counts): \(total())")
            turn(0, times: 20)
        }
        (general.endStretchTo, general.endSpeed) = (100, -1)  // one time, and no limit
        settings.general = general

        // A wheel that slows lets the page go at once: it can no longer hold it.
        recorder.posts = []
        turn(40, times: 5)
        XCTAssertEqual(phases(), [1])
        turn(4, times: 1)
        XCTAssertEqual(phases(), [1, 4])
        XCTAssertEqual(scroller.share, 0)
        let let_go = total()
        turn(40, times: 20)  // and speeding up again doesn't take it up again
        XCTAssertEqual(total(), let_go)

        // Turned back: a wobble does nothing; three counts do, and aren't lost.
        recorder.posts = []
        turn(-1, times: 2)
        turn(10, times: 5)
        turn(-1, times: 2)
        XCTAssertEqual(recorder.posts.count, 0)
        XCTAssertEqual(scroller.slowedAt, .top)
        turn(-1, times: 1)
        XCTAssertNil(scroller.slowedAt)
        turn(-10, times: 20)
        turn(0, times: 30)
        XCTAssertEqual(total(), -203)
        XCTAssertNil(scroller.slowedAt)  // going down from the top: nothing to stretch

        // Turned back while it is still stretching: at once the wheel as it is, and
        // as a scroll of its own.
        recorder.posts = []
        turn(10, times: 5)
        XCTAssertEqual(scroller.slowedAt, .top)
        let pushed = total()
        turn(-10, times: 10)
        XCTAssertNil(scroller.slowedAt)
        XCTAssertEqual(total(), pushed - 100)
        XCTAssertEqual(phases(), [1, 4, 1])
        turn(0, times: 30)

        // The wheel stopping lets the next push stretch it again.
        recorder.posts = []
        turn(10, times: 200)
        let first = total()
        turn(0, times: 20)
        turn(10, times: 200)
        XCTAssertEqual(total(), first * 2)
        XCTAssertEqual(phases(), [1, 4, 1, 4])

        // The page no longer at that end, or no longer saying: the wheel as it is.
        for look in [Look.at([]), .at([.bottom]), .cantTell] {
            scroller.look = .at([.top])
            turn(0, times: 20)
            turn(10, times: 30)
            XCTAssertEqual(scroller.slowedAt, .top)
            recorder.posts = []
            scroller.look = look
            turn(10, times: 30)
            XCTAssertNil(scroller.slowedAt)
            XCTAssertEqual(total(), 300)
            turn(0, times: 20)
        }

        // No stretch: let go at once, after the counts that found the page there.
        (general.endStretch, general.endStretchTo) = (0, 0)
        settings.general = general
        scroller.look = .at([.top])
        recorder.posts = []
        turn(10, times: 100)
        XCTAssertEqual(total(), 10)
        XCTAssertEqual(phases(), [1, 4])
        turn(0, times: 20)

        // With the setting off, nothing is held back.
        general.slowAtEnd = false
        settings.general = general
        recorder.posts = []
        turn(10, times: 50)
        XCTAssertNil(scroller.slowedAt)
        XCTAssertEqual(total(), 500)
    }

    /// A spinning wheel scrolls the window the pointer was over when it began to. With
    /// the pointer moved over another, nothing more is passed on, until the wheel has
    /// stopped or turned back.
    func testASpinStaysWithItsWindow() {
        let settings = Settings()
        var general = General()
        general.smooth = 20
        settings.general = general
        let recorder = Recorder()
        let scroller = Scroller(poster: recorder, screen: Fixed(density: 5), mmPerCount: 0.2,
                                settings: settings, sign: 1)
        var now = 0.0
        func turn(_ counts: Int, times: Int) {
            for _ in 0..<times {
                now += 0.01
                recorder.now = now
                if counts != 0 { scroller.wheel(counts, now: now) }
                if scroller.busy { scroller.tick(now: now) }
            }
        }
        func total() -> Int { recorder.posts.reduce(0) { $0 + $1.pixels } }
        func phases() -> [Int] { recorder.posts.map(\.phase).filter { $0 != 2 } }

        // Which window isn't known at first; then it is, and the spin is that one's.
        turn(10, times: 2)
        scroller.under = 7
        turn(10, times: 18)
        let before = total()
        XCTAssertGreaterThan(before, 150)
        // Over another window: the scroll ends at once, what was owed is dropped,
        // and no more is passed on, however long the wheel spins.
        scroller.under = 8
        turn(10, times: 50)
        XCTAssertEqual(total(), before)
        XCTAssertEqual(phases(), [1, 4])
        XCTAssertFalse(scroller.busy)
        // Not known for a moment: as it was.
        let left = total()
        scroller.under = nil
        turn(10, times: 5)
        XCTAssertEqual(total(), left)
        // Back over the first, with the wheel still spinning: still nothing.
        scroller.under = 7
        turn(10, times: 20)
        XCTAssertEqual(total(), left)
        XCTAssertEqual(phases(), [1, 4])
        // The wheel stops, and spins again there; over no window at all is then
        // as over another.
        turn(0, times: 20)
        turn(10, times: 20)
        XCTAssertGreaterThan(total(), left + 150)
        XCTAssertEqual(phases(), [1, 4, 1])
        scroller.under = 0
        let middle = total()
        turn(10, times: 20)
        XCTAssertEqual(total(), middle)
        // A wobble back doesn't make the spin the other window's; turning back does.
        scroller.under = 8
        turn(-2, times: 1)
        turn(10, times: 5)
        XCTAssertEqual(total(), middle)
        turn(-10, times: 20)
        XCTAssertLessThan(total(), middle - 150)
        XCTAssertEqual(phases(), [1, 4, 1, 4, 1])
        // And so does stopping: the next spin is for the window the pointer is over.
        turn(0, times: 20)
        scroller.under = 7
        recorder.posts = []
        turn(10, times: 20)
        turn(0, times: 20)
        XCTAssertGreaterThan(total(), 150)
        XCTAssertEqual(phases(), [1, 4])
    }

    func testAcceleration() {
        var general = General()
        XCTAssertEqual(general.gain(at: 20), 1)  // off
        general.accel = .same
        (general.both.from, general.both.to, general.both.gain) = (2, 10, 5)
        XCTAssertEqual(general.gain(at: 0), 1)
        XCTAssertEqual(general.gain(at: 2), 1)
        XCTAssertEqual(general.gain(at: 6), 3, accuracy: 1e-12)   // half way up
        XCTAssertEqual(general.gain(at: 4), 1 + 4 * 0.15625, accuracy: 1e-12)  // smoothstep(1/4)
        XCTAssertEqual(general.gain(at: 10), 5)
        XCTAssertEqual(general.gain(at: 30), 5)
        XCTAssertEqual(general.gain(at: 30, away: true), 5)  // the same both ways

        // Each direction with its own.
        general.accel = .split
        (general.away.from, general.away.to, general.away.gain) = (1, 5, 4)
        (general.toward.from, general.toward.to, general.toward.gain) = (4, 12, 2)
        XCTAssertEqual(general.gain(at: 3, away: true), 2.5, accuracy: 1e-12)
        XCTAssertEqual(general.gain(at: 3), 1)
        XCTAssertEqual(general.gain(at: 12, away: true), 4)
        XCTAssertEqual(general.gain(at: 12), 2)
        general.accel = .same

        // The scroller: a wheel turning at the top speed moves the page that much further.
        func scrolled(_ accel: AccelMode, _ counts: Int = 100) -> Int {
            let settings = Settings()
            var g = general
            (g.accel, g.smooth) = (accel, 0)
            settings.general = g
            let recorder = Recorder()
            let scroller = Scroller(poster: recorder, screen: Fixed(density: 5), mmPerCount: 0.1,
                                    settings: settings, sign: 1)
            scroller.turning = 12
            scroller.wheel(counts, now: 0)
            scroller.tick(now: 0.01)
            return recorder.posts.reduce(0) { $0 + $1.pixels }
        }
        XCTAssertEqual(scrolled(.off), 50)
        XCTAssertEqual(scrolled(.same), 250)
        XCTAssertEqual(scrolled(.split, -100), -100)  // towards the hand
        XCTAssertEqual(scrolled(.split, 100), 200)   // away from it

        // Saved speeds out of order are put apart. What was only on or off is the same
        // both ways; and the directions, not saved yet, start as both were.
        general = General()
        general.take(["accel": true, "accelFrom": 30, "accelTo": 3, "gain": 40])
        XCTAssertEqual(general.accel, .same)
        XCTAssertEqual(general.both.from, 19.5)
        XCTAssertEqual(general.both.to, 20)
        XCTAssertEqual(general.both.gain, 4)
        XCTAssertEqual(general.away, general.both)
        general.take(["accel": "split", "awayGain": 2, "awayFrom": 5, "towardFrom": 1])
        XCTAssertEqual(general.accel, .split)
        XCTAssertEqual(general.away.gain, 2)
        XCTAssertEqual(general.toward.from, 1)
    }

    func testDPIList() {
        // The MX Master 3S: 200 to 8000 in steps of 50.
        let list = dpiList([0x00, 0xC8, 0xE0, 0x32, 0x1F, 0x40, 0, 0, 0, 0])
        XCTAssertEqual(list.count, 157)
        XCTAssertEqual(list.first, 200)
        XCTAssertEqual(list[1], 250)
        XCTAssertEqual(list.last, 8000)
        // Separate values, no steps.
        XCTAssertEqual(dpiList([0x01, 0x90, 0x03, 0x20, 0x06, 0x40, 0, 0]), [400, 800, 1600])
    }

    func testSettingsFile() throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("logi-test-\(UUID().uuidString)/scroll.json")
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }

        // Nothing saved: the defaults.
        XCTAssertEqual(Store(path: path).general(), General())

        // A file from before there were general settings: the mouse with the most is taken.
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try #"{"mice": {"A": {"ratio": 3, "force": 20}, "B": {"ratio": 1.8, "smooth": 900, "trail": 0, "invert": true}}}"#
            .write(to: path, atomically: true, encoding: .utf8)
        var expected = General()
        (expected.ratio, expected.smooth, expected.trail, expected.invert) = (1.8, 200, 0, true)
        XCTAssertEqual(Store(path: path).general(), expected)

        // A change is saved, and the old settings under each mouse's name are dropped.
        var changed = expected
        changed.ratio = 2.25
        changed.invert = false
        Store(path: path).save(changed.changes(from: expected))
        XCTAssertEqual(Store(path: path).general(), changed)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
        XCTAssertNil(saved["mice"])

        // A mouse's settings are kept under its ID, a change at a time.
        let store = Store(path: path)
        XCTAssertNil(store.mouse("6E57B4B9"))
        store.saveMouse("6E57B4B9", name: "MX Master 3S", ["force": 100, "hires": true, "dpi": 1500])
        store.saveMouse("6E57B4B9", name: "MX Master 3S", ["dpi": 1250])
        store.save(["ratio": 2.0])  // saving the general settings leaves them be
        let kept = try XCTUnwrap(Store(path: path).mouse("6E57B4B9"))
        XCTAssertEqual(kept["dpi"] as? Int, 1250)
        XCTAssertEqual(kept["force"] as? Int, 100)
        XCTAssertEqual(kept["hires"] as? Bool, true)
        XCTAssertEqual(kept["name"] as? String, "MX Master 3S")
        XCTAssertNil(store.mouse("another"))
    }

    /// Older mice (e.g. MX Master 2S) only populate the first two bytes of 0x2121
    /// getWheelCapability and report 0 for ratchets and diameter; falling back keeps
    /// countsPerRotation non-zero and avoids dividing by zero.
    func testWheelGeometryFallbacks() {
        let master2S = wheelGeometry(caps: [8, 0x0E, 0, 0])
        XCTAssertEqual(master2S.multiplier, 8)
        XCTAssertEqual(master2S.ratchets, 24)
        XCTAssertEqual(master2S.diameterMM, 24)

        let master3S = wheelGeometry(caps: [8, 0x0E, 24, 24])
        XCTAssertEqual(master3S.multiplier, 8)
        XCTAssertEqual(master3S.ratchets, 24)
        XCTAssertEqual(master3S.diameterMM, 24)

        let empty = wheelGeometry(caps: [])
        XCTAssertEqual(empty.multiplier, 1)
        XCTAssertEqual(empty.ratchets, 24)
        XCTAssertEqual(empty.diameterMM, 24)
    }

    /// Non-finite mmPerCount or display density must not crash Scroller.tick or Stats.
    func testNonFiniteScrollDoesNotTrap() {
        let settings = Settings()
        let recorder = Recorder()
        let scroller = Scroller(poster: recorder, screen: Fixed(density: .infinity),
                                mmPerCount: .infinity, settings: settings, sign: 1)
        let pump = Pump(scroller: scroller, countsPerRotation: 0)
        pump.step(5, now: 0.01)
        pump.step(nil, now: 0.03)
        pump.step(nil, now: 0.20)
        XCTAssertTrue(pump.stats.speed.isFinite)
        XCTAssertEqual(recorder.posts.count, 0)
    }
}
