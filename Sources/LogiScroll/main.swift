// logi scroll: turns a Logitech MX mouse wheel into a trackpad-style scroller.
//
// 1. Puts the wheel in ratchet (or free-spin), disables SmartShift auto-switching,
//    and diverts hi-res wheel reports to HID++ (so the OS never sees native wheel
//    events).
// 2. Reads the raw HID++ wheel notifications.
// 3. Posts pixel-precise, phased ("continuous") scroll events, like a trackpad.
//
// The page follows the wheel through a fixed gear ratio. There is no glide: when
// the wheel stops, the page stops.
//
// Every usable mouse that is connected is driven at once, so whichever one is
// picked up just works. The ratio, the smoothing, its floor, the trail limit and
// the direction are general settings, the same for all mice. Each mouse also has
// settings of its own: the ratchet force (0 = free-spin), the wheel's resolution
// and the pointer's DPI, where the mouse has them. Those are kept in the mouse
// itself: they are read from it when it is found, and a change is sent to it.
//
// The window shows the general settings and live wheel statistics, and a page
// for each connected mouse. The general settings are kept in
// ~/.config/logi/scroll.json, and a change made in the window is saved there at
// once.

import AppKit
import LogiCore
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controller: Controller?
    private var model: PanelModel?
    private var window: NSWindow?
    private var signals: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        makeMenu()
        let poster = ScrollPoster()
        if !poster.allowed() {
            alert("Not allowed to post input events",
                  "Grant this app (or the terminal it was started from) Accessibility in "
                  + "System Settings > Privacy & Security, then start it again.")
            NSApp.terminate(nil)
            return
        }
        let settings = LogiCore.Settings(store: Store(path: Store.standard))
        print("# settings are kept in \(Store.standard.path)")
        let controller = Controller(settings: settings, poster: poster)
        self.controller = controller
        controller.start()

        let model = PanelModel(settings: settings)
        self.model = model
        let host = NSHostingController(rootView: PanelView(model: model))
        host.sizingOptions = .preferredContentSize  // the window is as big as its contents
        let window = NSWindow(contentViewController: host)
        window.title = "logi scroll"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.center()
        self.window = window
        model.window = window
        model.start()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        // ctrl-c or a kill: quit the same way as closing the window, handing the
        // wheels back.
        for number in [SIGINT, SIGTERM] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signals.append(source)
        }

        if optionsPlusRunning() {
            let warning = "Logi Options+ is running. It also receives the diverted wheel reports "
                + "and posts its own scroll events (double scrolling), and may reset the wheel "
                + "mode. Quit it while this runs."
            logWarning("warning: " + warning)
            alert("Logi Options+ is running", warning)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller?.shutdown()  // the wheels go back to the OS
    }

    private func alert(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    /// Without a menu there is no cmd-Q.
    private func makeMenu() {
        let main = NSMenu()
        let item = NSMenuItem()
        main.addItem(item)
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Quit logi scroll", action: #selector(NSApplication.terminate(_:)),
                                keyEquivalent: "q"))
        item.submenu = menu
        NSApp.mainMenu = main
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)  // a windowed app, even when started from a terminal
app.run()
