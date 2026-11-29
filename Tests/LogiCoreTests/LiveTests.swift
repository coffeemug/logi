import XCTest
@testable import LogiCore

/// Against real mice: run with LOGI_LIVE=1, with a mouse connected and no other
/// controller running. Takes each mouse's wheel over for a few seconds, changes its
/// resolution and DPI and puts them back. Posts no scroll events.
final class LiveTests: XCTestCase {
    final class Silent: Poster {
        func post(pixels: Int, phase: Phase, horizontal: Bool) {}
    }

    /// A mouse whose DPI isn't what is kept for it has it set right on connecting.
    func testKeptSettingsAreSetRightOnConnecting() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["LOGI_LIVE"] == "1",
                          "set LOGI_LIVE=1 to run against real mice")
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("logi-live-\(UUID().uuidString)/scroll.json")
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }

        func connect() throws -> (Controller, Mouse) {
            let settings = Settings(store: Store(path: path))
            let controller = Controller(settings: settings, poster: Silent())
            controller.start()
            let deadline = monotonic() + 12
            while settings.mice.mice.isEmpty && monotonic() < deadline {
                Thread.sleep(forTimeInterval: 0.1)
            }
            Thread.sleep(forTimeInterval: 0.5)
            guard let mouse = settings.mice.mice.values.first(where: { $0.dpis.count > 2 }) else {
                controller.shutdown()
                throw XCTSkip("no mouse with a DPI setting is connected")
            }
            return (controller, mouse)
        }

        // First sight of the mouse: what it has is kept.
        var (controller, mouse) = try connect()
        let (id, name, original) = (mouse.id, mouse.name, try XCTUnwrap(mouse.dpi))
        controller.shutdown()
        XCTAssertEqual(Store(path: path).mouse(id)?["dpi"] as? Int, original)
        print(">>> \(name) [\(id)] has DPI \(original); kept")

        // Something else is kept for it: connecting sets the mouse to that.
        let at = try XCTUnwrap(mouse.dpis.firstIndex(of: original))
        let other = mouse.dpis[at + 1 < mouse.dpis.count ? at + 1 : at - 1]
        Store(path: path).saveMouse(id, name: name, ["dpi": other])
        (controller, mouse) = try connect()
        XCTAssertEqual(mouse.dpi, other)
        controller.shutdown()

        // And back, the same way: the mouse really was at the other value.
        Store(path: path).saveMouse(id, name: name, ["dpi": original])
        (controller, mouse) = try connect()
        XCTAssertEqual(mouse.dpi, original)
        controller.shutdown()
    }

    func testSettingsReachTheMouse() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["LOGI_LIVE"] == "1",
                          "set LOGI_LIVE=1 to run against real mice")
        let settings = Settings()
        let controller = Controller(settings: settings, poster: Silent())
        controller.start()
        defer { controller.shutdown() }

        let deadline = monotonic() + 12
        while settings.mice.mice.isEmpty && monotonic() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
        }
        Thread.sleep(forTimeInterval: 1)
        let mice = settings.mice.mice
        XCTAssertFalse(mice.isEmpty, "no mouse was found")

        /// Seconds until the change has been sent and acknowledged.
        func settle(_ mouse: Mouse) -> Double? {
            mouse.saving = true
            let began = monotonic()
            while monotonic() - began < 2 {
                if !mouse.saving { return monotonic() - began }
                Thread.sleep(forTimeInterval: 0.002)
            }
            return nil
        }

        for (name, mouse) in mice {
            print(">>> \(name): force=\(mouse.force) hires=\(mouse.hires) dpi=\(mouse.dpi ?? 0) "
                  + "tunable=\(mouse.tunable) dpis=\(mouse.dpis.count)")
            let (hires, dpi) = (mouse.hires, mouse.dpi)
            mouse.hires = !hires
            XCTAssertNotNil(settle(mouse), "\(name): resolution change wasn't acknowledged")
            mouse.hires = hires
            XCTAssertNotNil(settle(mouse), "\(name): resolution change back wasn't acknowledged")
            if let dpi, let at = mouse.dpis.firstIndex(of: dpi), mouse.dpis.count > 1 {
                mouse.dpi = mouse.dpis[at + 1 < mouse.dpis.count ? at + 1 : at - 1]
                let took = settle(mouse)
                XCTAssertNotNil(took, "\(name): DPI change wasn't acknowledged")
                mouse.dpi = dpi
                XCTAssertNotNil(settle(mouse), "\(name): DPI change back wasn't acknowledged")
                print(String(format: "    a DPI change took %.0f ms", (took ?? 0) * 1000))
            }
        }
    }
}
