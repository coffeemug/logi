// The icon in the menu bar and its popover: shows the on/off switch, all general
// and per-mouse settings, and Quit directly from the menu bar.

import AppKit
import SwiftUI

final class StatusMenu: NSObject, NSPopoverDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let popover = NSPopover()
    private let interception: Interception
    private let model: PanelModel
    private var outsideClick: Any?

    init(interception: Interception, model: PanelModel) {
        self.interception = interception
        self.model = model
        super.init()
        let host = NSHostingController(rootView: PanelView(model: model))
        popover.contentViewController = host
        popover.contentSize = NSSize(width: PanelView.width, height: PanelView.height)
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        if let button = item.button {
            button.target = self
            button.action = #selector(togglePopover)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        refresh()
    }

    deinit {
        stopWatchingOutsideClicks()
    }

    /// Show whether the interception is on in the menu bar icon and popover header.
    func refresh() {
        let on = interception.isOn
        let image = NSImage(systemSymbolName: on ? "computermouse.fill" : "computermouse",
                            accessibilityDescription: "logi scroll")
        image?.isTemplate = true  // drawn in the menu bar's own colour
        item.button?.image = image
        model.syncStatus(isOn: on)
    }

    @objc private func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        guard let button = item.button else { return }
        refresh()
        model.start()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        NSApp.activate(ignoringOtherApps: true)
        watchOutsideClicks()
    }

    func popoverDidClose(_ notification: Notification) {
        stopWatchingOutsideClicks()
        model.stop()
    }

    /// Close the popover if the user clicks in another app while it is open.
    private func watchOutsideClicks() {
        stopWatchingOutsideClicks()
        outsideClick = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
            [weak self] _ in
            self?.popover.performClose(nil)
        }
    }

    private func stopWatchingOutsideClicks() {
        if let outsideClick {
            NSEvent.removeMonitor(outsideClick)
            self.outsideClick = nil
        }
    }
}
