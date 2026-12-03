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
// The app lives in the menu bar. Its menu has a switch that turns the
// interception of the wheels on and off, a row that opens the settings window,
// and Quit. The window shows the general settings and live wheel statistics, and
// a page for each connected mouse. The general settings are kept in
// ~/.config/logi/scroll.json, and a change made in the window is saved there at
// once.
//
// Starting the app while it is already running does nothing.

import AppKit
import IOKit.hid
import LogiCore
import SwiftUI

/// True if this is the only copy of the app running. Holds a lock on a file for as
/// long as the process lives; a second copy finds it taken.
func onlyCopy() -> Bool {
    let folder = Store.standard.deletingLastPathComponent()
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = open(folder.appendingPathComponent("lock").path, O_CREAT | O_RDWR, 0o644)
    return file < 0 || flock(file, LOCK_EX | LOCK_NB) == 0  // can't tell: carry on
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var interception: Interception?
    private var menu: StatusMenu?
    private var model: PanelModel?
    private var window: NSWindow?
    private var permissions: Permissions?  // while they are being asked for
    private var asking: NSWindow?          // and the window that asks
    private var signals: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        makeMenu()
        // ctrl-c or a kill: quit the same way as Quit, handing the wheels back.
        for number in [SIGINT, SIGTERM] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signals.append(source)
        }

        // With the permission, straight into the menu bar. Without, a window that
        // asks for it first, and nothing in the menu bar until it is given.
        if Permissions.accessibility {
            begin()
            // Starting an app brings it to the front, and this one has nothing to
            // show there: give the focus back to whatever had it.
            NSApp.hide(nil)
        } else {
            askForPermissions()
        }
    }

    private func askForPermissions() {
        let permissions = Permissions()
        self.permissions = permissions
        permissions.forget()  // so that the system asks afresh
        let host = NSHostingController(rootView: PermissionsView(permissions: permissions))
        host.sizingOptions = .preferredContentSize
        let window = NSWindow(contentViewController: host)
        window.title = "logi scroll"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        asking = window
        permissions.start = { [weak self] in
            guard let self else { return }
            self.asking = nil  // so that closing it doesn't quit
            window.close()
            self.leaveDockIfNoWindows()
            self.permissions = nil
            self.begin()
        }
        permissions.watch()
        show(window)
    }

    /// The permission is in place: go into the menu bar, and start intercepting.
    private func begin() {
        Permissions.listen()  // to read the mice; given along with Accessibility
        let settings = LogiCore.Settings(store: Store(path: Store.standard))
        print("# settings are kept in \(Store.standard.path)")
        let overlay = SideOverlay()
        settings.sideSwitched = { mode in
            DispatchQueue.main.async { overlay.show(mode) }
        }
        let interception = Interception(settings: settings, poster: ScrollPoster())
        self.interception = interception
        model = PanelModel(settings: settings)
        menu = StatusMenu(interception: interception) { [weak self] in self?.openWindow() }
        interception.set(true)
        menu?.refresh()
        if optionsPlusRunning() {  // the menu says so too
            logWarning("warning: Logi Options+ is running. It also receives the diverted wheel "
                       + "reports and posts its own scroll events (double scrolling), and may "
                       + "reset the wheel mode. Quit it while this runs.")
        }
    }

    /// Show the settings window, making it the first time.
    private func openWindow() {
        guard let model else { return }
        if window == nil {
            let host = NSHostingController(rootView: PanelView(model: model))
            host.sizingOptions = .preferredContentSize  // the window is as big as its contents
            let window = NSWindow(contentViewController: host)
            window.title = "logi scroll"
            // As System Settings has it: no bar of its own across the top. The list
            // and the page run to the top edge, with the close and minimise buttons
            // over the list.
            window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isMovableByWindowBackground = true
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            self.window = window
        }
        model.start()
        if let window { show(window) }
    }

    /// Bring a window up. While one is showing the app is an ordinary one, in the
    /// Dock and the cmd-tab switcher; otherwise it is in the menu bar only.
    private func show(_ window: NSWindow) {
        NSApp.setActivationPolicy(.regular)
        NSApp.unhide(nil)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func leaveDockIfNoWindows() {
        // After the window that is closing has gone.
        DispatchQueue.main.async {
            if !NSApp.windows.contains(where: { $0.isVisible && $0.styleMask.contains(.titled) }) {
                NSApp.setActivationPolicy(.accessory)
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        if let asking, notification.object as? NSWindow === asking {
            // The permissions window, shut without them given: there is nothing
            // else to show, so that is the end.
            NSApp.terminate(nil)
            return
        }
        model?.stop()  // nothing to keep up to date while the window is shut
        leaveDockIfNoWindows()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false  // the app stays in the menu bar
    }

    func applicationWillTerminate(_ notification: Notification) {
        interception?.shutdown()  // the wheels go back to the OS
    }

    /// The app has no menu bar of its own to show, but without a main menu cmd-Q and
    /// cmd-W don't work in the settings window.
    private func makeMenu() {
        let main = NSMenu()
        let item = NSMenuItem()
        main.addItem(item)
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Close Window", action: #selector(NSWindow.performClose(_:)),
                                keyEquivalent: "w"))
        menu.addItem(NSMenuItem(title: "Quit logi scroll", action: #selector(NSApplication.terminate(_:)),
                                keyEquivalent: "q"))
        item.submenu = menu
        NSApp.mainMenu = main
    }
}

if !onlyCopy() {
    exit(0)  // already running: nothing to do
}
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)  // in the menu bar only: no Dock icon
app.run()
