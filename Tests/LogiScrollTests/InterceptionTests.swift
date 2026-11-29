import LogiCore
import XCTest
@testable import LogiScroll

/// Against real mice: run with LOGI_LIVE=1, with a mouse connected and no other
/// controller running. Posts no scroll events.
final class InterceptionTests: XCTestCase {
    final class Silent: Poster {
        func post(pixels: Int, phase: Phase, horizontal: Bool) {}
    }

    private func wait(_ seconds: Double, until done: () -> Bool) -> Bool {
        let deadline = monotonic() + seconds
        while monotonic() < deadline {
            if done() { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return done()
    }

    func testSwitchingOffHandsTheMiceBackAndOnTakesThemAgain() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["LOGI_LIVE"] == "1",
                          "set LOGI_LIVE=1 to run against real mice")
        let settings = LogiCore.Settings()
        let interception = Interception(settings: settings, poster: Silent())
        XCTAssertEqual(interception.summary, "Off")

        interception.set(true)
        XCTAssertTrue(wait(12) { !settings.mice.mice.isEmpty }, "no mouse was found")
        print(">>> on: \(interception.summary)")

        interception.set(false)
        XCTAssertEqual(interception.summary, "Off")
        XCTAssertTrue(wait(6) { settings.mice.mice.isEmpty }, "the mice weren't let go")

        // Straight back on: the mice must be free to take again.
        interception.set(true)
        XCTAssertTrue(wait(12) { !settings.mice.mice.isEmpty }, "the mice weren't taken again")
        print(">>> on again: \(interception.summary)")
        interception.shutdown()
        XCTAssertTrue(settings.mice.mice.isEmpty)
    }
}
