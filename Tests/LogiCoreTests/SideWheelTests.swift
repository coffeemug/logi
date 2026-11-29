import AppKit
import CoreAudio
import XCTest
@testable import LogiCore

final class SideWheelTests: XCTestCase {
    final class Output: SideOutput, Poster {
        var keys: [MediaKey] = []
        var scrolls: [(pixels: Int, phase: Phase, horizontal: Bool)] = []

        func key(_ key: MediaKey) { keys.append(key) }
        func post(pixels: Int, phase: Phase, horizontal: Bool) { scrolls.append((pixels, phase, horizontal)) }
    }

    struct Fixed: Density {
        func pointsPerMM() -> Double { 5 }
    }

    private func wheel(_ output: Output, ratio: Double = 1, smooth: Double = 0,
                       perStep: Int = 2) -> SideWheel {
        SideWheel(output: output, poster: output, screen: Fixed(), settings: Settings(),
                  sign: -1, perTurn: 120, diameterMM: 12, ratio: ratio, smooth: smooth,
                  perStep: perStep)
    }

    /// Turn the wheel by `counts` every 8 ms for a while, then let it come to rest.
    private func turn(_ side: SideWheel, _ counts: Int, times: Int, mode: SideMode,
                      from start: Double = 0) -> Double {
        var now = start
        for _ in 0..<times {
            side.step(counts, mode: mode, now: now)
            now += 0.008
        }
        while side.busy {
            side.step(0, mode: mode, now: now)
            now += 0.008
        }
        return now
    }

    func testVolumeAndBrightnessGoInSteps() {
        let output = Output()
        let side = wheel(output)
        // A full turn clockwise (which the wheel counts as negative), unsmoothed: a
        // step up every two counts.
        let now = turn(side, -1, times: 120, mode: .volume)
        XCTAssertEqual(output.keys.count, 60)
        XCTAssertTrue(output.keys.allSatisfy { $0 == .volumeUp })
        output.keys = []
        _ = turn(side, 2, times: 10, mode: .brightness, from: now + 1)  // the other way: down
        XCTAssertEqual(output.keys.count, 10)
        XCTAssertTrue(output.keys.allSatisfy { $0 == .brightnessDown })
        XCTAssertTrue(output.scrolls.isEmpty)

        // Ten counts to a step: a full turn is twelve steps.
        let coarse = Output()
        _ = turn(wheel(coarse, perStep: 10), -1, times: 120, mode: .volume)
        XCTAssertEqual(coarse.keys.count, 12)
    }

    func testTheSettingsInUse() {
        // As built into the app: three counts to a step, smoothed over 100 ms. A full
        // turn at an even pace is 40 steps, less what is dropped when the wheel stops.
        let output = Output()
        let side = SideWheel(output: output, poster: output, screen: Fixed(), settings: Settings(),
                             sign: -1, perTurn: 120, diameterMM: 12)
        _ = turn(side, -1, times: 120, mode: .volume)
        XCTAssertLessThanOrEqual(output.keys.count, 40)
        XCTAssertGreaterThan(output.keys.count, 30)
    }

    func testSmoothingComesBeforeEveryMode() {
        // Smoothed, the steps come out later than the turning went in, and what is
        // still owed when the wheel stops is dropped: fewer steps than unsmoothed.
        let (plain, smoothed) = (Output(), Output())
        _ = turn(wheel(plain), -2, times: 30, mode: .volume)
        _ = turn(wheel(smoothed, smooth: 0.1), -2, times: 30, mode: .volume)
        XCTAssertEqual(plain.keys.count, 30)
        XCTAssertLessThan(smoothed.keys.count, 30)
        XCTAssertGreaterThan(smoothed.keys.count, 15)

        // The same for scrolling: less distance, in more and smaller pieces at the start.
        let (plainScroll, smoothScroll) = (Output(), Output())
        _ = turn(wheel(plainScroll), 2, times: 30, mode: .scroll)
        _ = turn(wheel(smoothScroll, smooth: 0.1), 2, times: 30, mode: .scroll)
        let distance = { (o: Output) in abs(o.scrolls.reduce(0) { $0 + $1.pixels }) }
        XCTAssertLessThan(distance(smoothScroll), distance(plainScroll))
        XCTAssertGreaterThan(distance(smoothScroll), distance(plainScroll) / 2)
        XCTAssertLessThan(abs(smoothScroll.scrolls[0].pixels), abs(plainScroll.scrolls[0].pixels))
    }

    func testScrollingGoesSidewaysByTheRatio() {
        let output = Output()
        _ = turn(wheel(output), 2, times: 60, mode: .scroll)
        XCTAssertTrue(output.scrolls.allSatisfy(\.horizontal))
        XCTAssertEqual(output.scrolls.first?.phase, .began)
        XCTAssertEqual(output.scrolls.last?.phase, .ended)
        // A full turn (120 counts) of a 12 mm wheel at ratio 1: its circumference,
        // 37.7 mm, at 5 points a mm.
        let once = output.scrolls.reduce(0) { $0 + $1.pixels }
        XCTAssertEqual(Double(abs(once)), Double.pi * 12 * 5, accuracy: 1.5)
        let double = Output()
        _ = turn(wheel(double, ratio: 2), 2, times: 60, mode: .scroll)
        XCTAssertEqual(Double(abs(double.scrolls.reduce(0) { $0 + $1.pixels })), Double.pi * 12 * 10, accuracy: 1.5)
        XCTAssertTrue(output.keys.isEmpty)
    }

    /// The events made for the system are what it makes itself for a key.
    func testTheEventsAreWhatTheSystemExpects() throws {
        let key = try XCTUnwrap(SystemSideOutput.keyEvents(.volumeUp, down: true).first)
        let press = try XCTUnwrap(NSEvent(cgEvent: key))
        XCTAssertEqual(press.type, .systemDefined)
        XCTAssertEqual(press.subtype.rawValue, 8)
        XCTAssertEqual(press.data1 >> 16, 0)          // the key: volume up
        XCTAssertEqual((press.data1 >> 8) & 0xFF, 0xA)  // down
        XCTAssertTrue(press.modifierFlags.contains([.option, .shift]))
    }

    /// Presses the real volume key once up and once down. Run with LOGI_LIVE=1.
    func testAVolumeStepIsAFineOne() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["LOGI_LIVE"] == "1",
                          "set LOGI_LIVE=1 to press the real volume keys")
        func level() -> Float32? {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var device = AudioObjectID(kAudioObjectUnknown)
            var size = UInt32(MemoryLayout<AudioObjectID>.size)
            guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                             &size, &device) == noErr else { return nil }
            address = AudioObjectPropertyAddress(mSelector: 0x766D_7663,  // the main volume
                                                 mScope: kAudioDevicePropertyScopeOutput,
                                                 mElement: kAudioObjectPropertyElementMain)
            var level: Float32 = 0
            size = UInt32(MemoryLayout<Float32>.size)
            return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &level) == noErr ? level : nil
        }
        let output = SystemSideOutput()
        let before = try XCTUnwrap(level(), "the sound output has no volume to set")
        let up = before < 0.9
        output.key(up ? .volumeUp : .volumeDown)
        Thread.sleep(forTimeInterval: 0.4)
        let moved = try XCTUnwrap(level())
        output.key(up ? .volumeDown : .volumeUp)
        Thread.sleep(forTimeInterval: 0.4)
        let after = try XCTUnwrap(level())
        print(String(format: ">>> volume %.4f -> %.4f -> %.4f", before, moved, after))
        XCTAssertEqual(abs(Double(moved - before)), 1.0 / 64, accuracy: 0.006)  // a quarter of a key's step
        XCTAssertEqual(after, before, accuracy: 0.004)
    }
}
