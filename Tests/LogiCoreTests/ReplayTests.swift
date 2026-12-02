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

    /// A page found at the end the wheel is turning it towards: the wheel counts for
    /// less and less, halving with each half-life, and then for nothing, until it is
    /// turned back, or stops, or the page is no longer at that end.
    func testSlowingAtTheEndOfAPage() {
        let settings = Settings()
        var general = General()
        (general.smooth, general.slowAtEnd, general.endFade, general.endPush) = (0, true, 100, 0)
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
                if counts != 0 { scroller.wheel(counts, now: now) }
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
        XCTAssertEqual(scroller.share(now: now), 1)
        XCTAssertEqual(phases(), [1, 4])

        // At the top, turning up at 1000 pixels a second: it halves every 100 ms,
        // which comes to 1000 x 0.1 / ln 2 = 144 pixels in all. Then the scroll
        // ends, with the wheel still turning.
        recorder.posts = []
        scroller.look = .at([.top])
        turn(10, times: 10)
        XCTAssertEqual(scroller.slowedAt, .top)
        XCTAssertEqual(scroller.share(now: now + 0.01), 0.5, accuracy: 1e-9)
        turn(10, times: 190)
        XCTAssertTrue((140...150).contains(total()), "\(total())")
        XCTAssertEqual(phases(), [1, 4])
        XCTAssertLessThan(recorder.posts.last!.time, now - 1)
        // Going down: each 100 ms brings about half of what the one before did.
        func within(_ from: Double, _ to: Double) -> Int {
            let start = now - 2
            return recorder.posts.filter { $0.time > start + from && $0.time <= start + to + 1e-9 }
                .reduce(0) { $0 + $1.pixels }
        }
        XCTAssertGreaterThan(within(0, 0.1), within(0.1, 0.2))
        XCTAssertEqual(Double(within(0.1, 0.2)), Double(within(0, 0.1)) / 2, accuracy: 6)
        XCTAssertEqual(Double(within(0.2, 0.3)), Double(within(0.1, 0.2)) / 2, accuracy: 4)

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
        XCTAssertNil(scroller.slowedAt)  // going down from the top: nothing to slow

        // Turned back while it is still slowing: at once the wheel as it is.
        recorder.posts = []
        turn(10, times: 10)
        XCTAssertEqual(scroller.slowedAt, .top)
        let pushed = total()
        turn(-10, times: 10)
        XCTAssertNil(scroller.slowedAt)
        XCTAssertEqual(total(), pushed - 100)
        XCTAssertEqual(phases(), [1, 4, 1])  // and as a scroll of its own
        turn(0, times: 30)

        // The wheel stopping lets the next push start whole again.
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

        // No half-life: cut off at once, after the counts that found the page there.
        general.endFade = 0
        settings.general = general
        scroller.look = .at([.top])
        recorder.posts = []
        turn(10, times: 100)
        XCTAssertEqual(total(), 10)
        XCTAssertEqual(phases(), [1, 4])
        turn(0, times: 20)

        // A limit to how far the page is pushed: 20% of the 500 points that show of
        // it is 100 pixels, which a fast wheel comes up to as a slow one does, after
        // the counts that found the page there. Its height not known: no limit.
        (general.endFade, general.endPush) = (1e9, 20)
        settings.general = general
        recorder.posts = []
        turn(10, times: 50)
        XCTAssertTrue((499...500).contains(total()), "\(total())")  // but for the long half-life
        turn(0, times: 20)
        scroller.pageHeight = 500
        for counts in [10, 40] {
            recorder.posts = []
            turn(counts, times: 300)
            XCTAssertTrue((counts + 95...counts + 100).contains(total()), "\(counts): \(total())")
            XCTAssertEqual(phases(), [1, 4])
            turn(0, times: 20)
        }
        // Both together: less than either alone.
        general.endFade = 100
        settings.general = general
        recorder.posts = []
        turn(10, times: 300)
        XCTAssertTrue((50...90).contains(total()), "\(total())")
        turn(0, times: 20)

        // No push allowed: cut off at once.
        general.endPush = 0
        settings.general = general
        recorder.posts = []
        turn(10, times: 100)
        XCTAssertEqual(total(), 10)
        turn(0, times: 20)

        // With the setting off, nothing is slowed.
        general.slowAtEnd = false
        settings.general = general
        recorder.posts = []
        turn(10, times: 50)
        XCTAssertNil(scroller.slowedAt)
        XCTAssertEqual(total(), 500)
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
}
