// Switching the interception of the mice's wheels on and off.

import Foundation
import IOKit.hid
import LogiCore

/// Owns the controller. On: every usable mouse's wheel is taken over. Off: the
/// wheels are handed back to the OS, and the mice left alone.
final class Interception {
    let settings: LogiCore.Settings
    private let poster: Poster
    private(set) var isOn = false  // what was last asked for
    private var controller: Controller?  // only touched on the queue
    // Starting and stopping happen in the order asked for, off the main thread: a
    // stop waits for the wheels to be handed back, and a start straight after it
    // must find the mice free.
    private let queue = DispatchQueue(label: "interception")

    init(settings: LogiCore.Settings, poster: Poster) {
        self.settings = settings
        self.poster = poster
    }

    func set(_ on: Bool) {
        if on == isOn { return }
        isOn = on
        queue.async { [self] in
            if on {
                controller = Controller(settings: settings, poster: poster)
                controller?.start()
            } else {
                controller?.shutdown()
                controller = nil
            }
        }
    }

    /// Stop, and wait for the wheels to be handed back.
    func shutdown() {
        isOn = false
        queue.sync {
            controller?.shutdown()
            controller = nil
        }
    }

    /// One line on what is going on, for the menu.
    var summary: String {
        if !isOn { return "Off" }
        if optionsPlusRunning() {
            // It also takes the wheel over: double scrolling, and the wheel mode reset.
            return "Quit Logi Options+: it conflicts"
        }
        let names = settings.mice.mice.keys.sorted()
        return names.isEmpty ? "Looking for mice\u{2026}" : names.joined(separator: ", ")
    }
}
