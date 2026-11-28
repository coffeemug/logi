// The icon in the menu bar and its menu: a switch for the interception, a row that
// opens the settings window, and Quit.

import AppKit

/// An on/off switch that is drawn here.
///
/// The system's own switch draws itself grey when its window isn't the active one,
/// and a menu never is: so in a menu it looks off when it is on.
final class PillSwitch: NSView {
    var isOn = false {
        didSet { needsDisplay = true }
    }
    var changed: ((Bool) -> Void)?

    override var intrinsicContentSize: NSSize { NSSize(width: 38, height: 22) }

    override func draw(_ dirtyRect: NSRect) {
        let track = bounds.insetBy(dx: 0.5, dy: 0.5)
        (isOn ? NSColor.controlAccentColor : NSColor.tertiaryLabelColor).setFill()
        NSBezierPath(roundedRect: track, xRadius: track.height / 2, yRadius: track.height / 2).fill()
        let size = track.height - 4
        let knob = NSRect(x: isOn ? track.maxX - size - 2 : track.minX + 2, y: track.minY + 2,
                          width: size, height: size)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
        shadow.shadowBlurRadius = 1.5
        shadow.shadowOffset = NSSize(width: 0, height: -0.5)
        shadow.set()
        NSColor.white.setFill()
        NSBezierPath(ovalIn: knob).fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    override func mouseDown(with event: NSEvent) {}  // the click is taken on the way up

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) {
            isOn.toggle()
            changed?(isOn)
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// The menu's first row: the app's name, a line on what it is doing, and a switch.
final class SwitchRow: NSView {
    private let subtitle = NSTextField(labelWithString: "")
    private let toggle = PillSwitch()
    var switched: ((Bool) -> Void)?

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 260, height: 48))
        let title = NSTextField(labelWithString: "logi scroll")
        title.font = .systemFont(ofSize: 13, weight: .medium)
        subtitle.font = .systemFont(ofSize: 11)
        subtitle.textColor = .secondaryLabelColor
        subtitle.lineBreakMode = .byTruncatingTail
        toggle.changed = { [weak self] on in self?.switched?(on) }
        for view in [title, subtitle, toggle] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 260),
            heightAnchor.constraint(equalToConstant: 48),
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            title.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            subtitle.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            subtitle.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 1),
            subtitle.trailingAnchor.constraint(lessThanOrEqualTo: toggle.leadingAnchor, constant: -10),
            toggle.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            toggle.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("not used")
    }

    func show(on: Bool, summary: String) {
        toggle.isOn = on
        subtitle.stringValue = summary
    }

}

final class StatusMenu: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let row = SwitchRow()
    private let interception: Interception
    private let open: () -> Void

    init(interception: Interception, open: @escaping () -> Void) {
        self.interception = interception
        self.open = open
        super.init()
        let menu = NSMenu()
        menu.delegate = self
        let first = NSMenuItem()
        first.view = row
        menu.addItem(first)
        menu.addItem(.separator())
        let opener = NSMenuItem(title: "Open logi", action: #selector(openWindow), keyEquivalent: "")
        opener.target = self
        menu.addItem(opener)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)),
                                keyEquivalent: "q"))
        item.menu = menu
        row.switched = { [weak self] on in
            guard let self else { return }
            self.interception.set(on)
            self.refresh()
        }
        refresh()
    }

    /// Show whether the interception is on: in the icon, and in the menu's first row.
    func refresh() {
        let on = interception.isOn
        let image = NSImage(systemSymbolName: on ? "computermouse.fill" : "computermouse",
                            accessibilityDescription: "logi scroll")
        image?.isTemplate = true  // drawn in the menu bar's own colour
        item.button?.image = image
        row.show(on: on, summary: interception.summary)
    }

    func menuWillOpen(_ menu: NSMenu) {
        refresh()  // the mice may have come or gone
    }

    @objc private func openWindow() {
        open()
    }
}
