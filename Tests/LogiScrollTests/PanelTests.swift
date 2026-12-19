import AppKit
import LogiCore
import SwiftUI
import XCTest
@testable import LogiScroll

/// The window's pages, with mice that aren't there.
final class PanelTests: XCTestCase {
    private func model() -> PanelModel {
        let settings = LogiCore.Settings()
        // An MX Master 3S: the ratchet is only on or off, and the DPI can be set.
        settings.attach(Mouse(name: "MX Master 3S", tunable: false,
                              dpis: Array(stride(from: 200, through: 8000, by: 50)),
                              force: 100, hires: false, dpi: 1500, side: .volume,
                              buttons: LogiCore.Button.allCases))
        // A mouse whose force can be set, and whose DPI can't.
        settings.attach(Mouse(name: "MX Anywhere 3S", tunable: true, dpis: [],
                              force: 40, hires: true, dpi: nil,
                              buttons: [.ratchet, .middle, .back, .forward]))
        let model = PanelModel(settings: settings)
        model.start()
        return model
    }

    func testAMousePageShowsWhatTheMouseHas() {
        let model = model()
        XCTAssertEqual(model.mice.map(\.id), ["MX Anywhere 3S", "MX Master 3S"])  // in name order
        let master = model.mice[1], anywhere = model.mice[0]
        XCTAssertEqual(master.forceText, "ratchet")
        XCTAssertEqual(master.dpiValue, 1500)
        XCTAssertEqual(anywhere.forceText, "40%")

        // The ratchet that is only on or off: the slider has just its two ends.
        master.force = 30
        master.forceChanged()
        XCTAssertEqual(master.force, 0)
        XCTAssertEqual(master.forceText, "free-spin")
        XCTAssertEqual(master.mouse.force, 0)
        XCTAssertTrue(master.mouse.saving)
        master.poll()
        XCTAssertEqual(master.note, "Saving\u{2026}")

        master.dpiAt = 20
        master.dpiChanged()
        XCTAssertEqual(master.mouse.dpi, 1200)
        anywhere.hires = false
        anywhere.hiresChanged()
        XCTAssertFalse(anywhere.mouse.hires)

        // The side wheel: only a mouse that has one says what it does; the window sets it.
        XCTAssertTrue(master.mouse.hasSideWheel)
        XCTAssertFalse(anywhere.mouse.hasSideWheel)
        XCTAssertEqual(master.side, .volume)
        master.side = .brightness
        master.sideChanged()
        XCTAssertEqual(master.mouse.side, .brightness)
        master.mouse.side = .scroll  // changed by a button: the window keeps up
        master.poll()
        XCTAssertEqual(master.side, .scroll)

        // The buttons: each starts with what is usual for it, and can be given
        // something else to do, or a shortcut.
        XCTAssertEqual(master.actions[.ratchet], .own)
        XCTAssertEqual(master.actions[.thumb], .side)
        XCTAssertEqual(master.actions[.tap], .nothing)
        XCTAssertEqual(LogiCore.Button.thumb.title(.side), "Switch side wheel mode")
        XCTAssertEqual(LogiCore.Button.back.title(.own), "Back")
        XCTAssertFalse(LogiCore.Button.middle.choices(sideWheel: false).contains(.side))
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift],
                                     timestamp: 0, windowNumber: 0, context: nil, characters: "K",
                                     charactersIgnoringModifiers: "k", isARepeat: false, keyCode: 40)!
        let shortcut = Shortcut(event)
        XCTAssertEqual(shortcut.label, "\u{21E7}\u{2318}K")
        XCTAssertEqual(shortcut.flags, 0x120000)
        master.set(.middle, .shortcut(shortcut))
        XCTAssertEqual(master.mouse.actions[.middle], .shortcut(shortcut))
        XCTAssertEqual(LogiCore.Button.middle.title(master.actions[.middle]!), "\u{21E7}\u{2318}K")
        let kept = master.mouse.savedButtons
        XCTAssertEqual(kept["thumb"] as? String, "side")
        XCTAssertEqual((kept["middle"] as? [String: Any])?["key"] as? Int, 40)
    }

    func testTheGeneralPageSetsTheSettings() {
        let model = model()
        model.ratio = 1.83
        model.smooth = 99.6
        model.trail = 20.8  // the slider's last step: no limit
        model.invert = true
        model.changed()
        var expected = General()
        (expected.ratio, expected.smooth, expected.trail, expected.invert) = (1.85, 100, 0, true)
        XCTAssertEqual(model.settings.general, expected)
        XCTAssertEqual(model.ratioText, "\u{00d7}1.85")
        XCTAssertEqual(model.trailText, "no limit")
        model.trail = 2.4
        XCTAssertEqual(model.trailText, "2.5 mm")
        XCTAssertFalse(model.settings.general.slowAtEnd)
        model.slowAtEnd = true
        model.changed()
        XCTAssertTrue(model.settings.general.slowAtEnd)
        XCTAssertEqual(model.settings.general.endStretch, 100)
        model.endStretch = 204
        model.changed()
        XCTAssertEqual(model.settings.general.endStretch, 200)
        XCTAssertEqual(model.settings.general.endStretchTo, 200)  // never the shorter of the two
        model.endStretchTo = 296
        model.changed()
        XCTAssertEqual(model.settings.general.endStretchTo, 300)
        XCTAssertEqual(model.endStretchText, "200\u{2013}300")
        XCTAssertEqual(model.settings.general.endSpeedFrom, 500)
        XCTAssertEqual(model.endSpeedFrom, 50)  // shown in cm/s
        XCTAssertEqual(model.endRampText, "50\u{2013}150")
        (model.endSpeedFrom, model.endSpeedTo) = (98, 452)
        model.changed()
        XCTAssertEqual(model.settings.general.endSpeedFrom, 1000)
        XCTAssertEqual(model.settings.general.endSpeedTo, 4500)
        XCTAssertEqual(model.endSpeedText, "150")
        XCTAssertEqual(model.settings.general.endSpeed, 1500)
        XCTAssertEqual(model.endSpeed, 150)  // shown in cm/s
        model.endSpeed = 204
        model.changed()
        XCTAssertEqual(model.settings.general.endSpeed, 2050)
        model.endSpeed = 305  // the slider's last step: no limit
        model.changed()
        XCTAssertEqual(model.settings.general.endSpeed, -1)
        XCTAssertEqual(model.endSpeedText, "no limit")
        (model.endStretch, model.endStretchTo, model.endSpeed) = (100, 100, 150)
        (model.endSpeedFrom, model.endSpeedTo) = (50, 150)
        model.slowAtEnd = false
        model.changed()

        // The acceleration.
        model.accel = .split
        (model.away.from, model.away.to, model.away.gain) = (1.3, 12.6, 3.24)
        model.changed()
        XCTAssertEqual(model.settings.general.accel, .split)
        XCTAssertEqual(model.settings.general.away.from, 1.5)
        XCTAssertEqual(model.settings.general.away.to, 12.5)
        XCTAssertEqual(model.settings.general.away.gain, 3.2)
        XCTAssertEqual(model.settings.general.toward, Curve())
        XCTAssertEqual(model.speedText(model.away), "1.5\u{2013}12.5")
        XCTAssertEqual(model.gainText(model.away), "\u{00d7}3.2")
    }

    /// Photographs the popover panel as the app shows it, into LOGI_SHOTS, if that is set.
    func testTheWindowAsShown() throws {
        guard let folder = ProcessInfo.processInfo.environment["LOGI_SHOTS"] else {
            throw XCTSkip("set LOGI_SHOTS to a folder to photograph the window into")
        }
        _ = NSApplication.shared
        let host = NSHostingController(rootView: PanelView(model: model()))
        host.sizingOptions = .preferredContentSize
        let window = NSWindow(contentViewController: host)
        window.styleMask = [.borderless]
        window.setFrameOrigin(NSPoint(x: 60, y: 200))
        window.orderFrontRegardless()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.6))
        let shot = Process()
        shot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        shot.arguments = ["-x", "-o", "-l", String(window.windowNumber), folder + "/window.png"]
        try shot.run()
        shot.waitUntilExit()
        window.close()
    }

    /// Toggling interception from the popover header updates the summary and invokes the callback.
    func testPopoverToggleAndSummary() {
        let settings = LogiCore.Settings()
        settings.attach(Mouse(name: "MX Master 2S", tunable: false, dpis: [1000],
                              force: 100, hires: true, dpi: 1000, side: .scroll,
                              buttons: [.ratchet, .middle]))
        var toggled: [Bool] = []
        let model = PanelModel(settings: settings, isOn: true, onToggle: { toggled.append($0) })
        model.start()
        XCTAssertTrue(model.isOn)
        XCTAssertEqual(model.summary, "MX Master 2S")
        model.setOn(false)
        XCTAssertFalse(model.isOn)
        XCTAssertEqual(model.summary, "Off")
        XCTAssertEqual(toggled, [false])
        model.setOn(true)
        XCTAssertTrue(model.isOn)
        XCTAssertEqual(model.summary, "MX Master 2S")
        XCTAssertEqual(toggled, [false, true])
        model.stop()
    }

    /// Draws each page into LOGI_SHOTS, if that is set, to be looked at.
    func testPagesDraw() throws {
        // The window that asks for the permission.
        for (name, given) in [("permission", false), ("permission, given", true)] {
            let permissions = Permissions()
            permissions.accessibility = given
            let host = NSHostingView(rootView: PermissionsView(permissions: permissions))
            host.frame = CGRect(origin: .zero, size: host.fittingSize)
            host.layoutSubtreeIfNeeded()
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            XCTAssertGreaterThan(image.pixelsHigh, 100)
            if let folder = ProcessInfo.processInfo.environment["LOGI_SHOTS"] {
                try image.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
            }
        }

        // The display for a change of what the side wheel does.
        let overlay = NSHostingView(rootView: SideOverlayView(mode: .volume).padding(20).background(Color.gray))
        overlay.frame = CGRect(origin: .zero, size: overlay.fittingSize)
        overlay.layoutSubtreeIfNeeded()
        let overlayImage = try XCTUnwrap(overlay.bitmapImageRepForCachingDisplay(in: overlay.bounds))
        overlay.cacheDisplay(in: overlay.bounds, to: overlayImage)
        XCTAssertGreaterThan(overlayImage.pixelsWide, 200)
        if let folder = ProcessInfo.processInfo.environment["LOGI_SHOTS"] {
            try overlayImage.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: folder).appendingPathComponent("side overlay.png"))
        }

        let model = model()
        for (page, accel) in [(PanelModel.generalPage, AccelMode.same), (PanelModel.generalPage, .split)]
            + model.mice.map({ ($0.id, .split) }) {
            model.accel = accel
            model.picked = page
            let host = NSHostingView(rootView: PanelView(model: model))
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            XCTAssertGreaterThan(image.pixelsWide, 400)
            if let folder = ProcessInfo.processInfo.environment["LOGI_SHOTS"] {
                try image.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(page)\(accel == .same ? ", same" : "").png"))
            }
        }
    }
}
