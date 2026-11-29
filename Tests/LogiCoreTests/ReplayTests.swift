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
