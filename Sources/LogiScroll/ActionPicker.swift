// The control that says what a button does: one of a few things picked from a
// menu, or a shortcut typed into it.

import AppKit
import LogiCore
import SwiftUI

extension Shortcut {
    /// Keys that have no character of their own to be shown by, by their codes.
    static let names: [Int: String] = [
        36: "\u{21A9}", 48: "\u{21E5}", 49: "Space", 51: "\u{232B}", 53: "\u{238B}", 76: "\u{2305}",
        117: "\u{2326}", 115: "\u{2196}", 119: "\u{2198}", 116: "\u{21DE}", 121: "\u{21DF}",
        123: "\u{2190}", 124: "\u{2192}", 125: "\u{2193}", 126: "\u{2191}",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8",
        101: "F9", 109: "F10", 103: "F11", 111: "F12",
    ]

    /// The key just pressed, with the modifier keys held with it.
    init(_ event: NSEvent) {
        let flags = event.modifierFlags.intersection([.control, .option, .shift, .command])
        var label = ""
        if flags.contains(.control) { label += "\u{2303}" }
        if flags.contains(.option) { label += "\u{2325}" }
        if flags.contains(.shift) { label += "\u{21E7}" }
        if flags.contains(.command) { label += "\u{2318}" }
        let key = Int(event.keyCode)
        label += Shortcut.names[key] ?? event.charactersIgnoringModifiers?.uppercased() ?? "key \(key)"
        self.init(key: key, flags: UInt64(flags.rawValue), label: label)
    }
}

/// A menu of the things a button can do, the last of which is to type a shortcut:
/// the next key pressed, with whatever modifier keys are held, is then taken as it.
/// Escape alone leaves things as they were.
struct ActionPicker: View {
    let button: LogiCore.Button
    let choices: [Action]
    let action: Action
    let set: (Action) -> Void
    @State private var monitor: Any?

    var body: some View {
        Menu {
            // A picker, so that the menu keeps a column for the tick and every
            // name starts at the same place. A shortcut in use is one more entry.
            Picker("", selection: Binding(get: { choices.firstIndex(of: action) ?? -1 },
                                          set: { at in
                                              stop()
                                              if choices.indices.contains(at) { set(choices[at]) }
                                          })) {
                ForEach(Array(choices.enumerated()), id: \.offset) { at, choice in
                    Text(button.title(choice)).tag(at)
                }
                if !choices.contains(action) {
                    Text(button.title(action)).tag(-1)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            Divider()
            SwiftUI.Button("Record shortcut\u{2026}", action: record)
        } label: {
            Text(monitor != nil ? "Type shortcut\u{2026}" : button.title(action))
        }
        .fixedSize()
        .onDisappear(perform: stop)
    }

    private func record() {
        stop()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let plain = event.modifierFlags.intersection([.control, .option, .shift, .command]).isEmpty
            if !(event.keyCode == 53 && plain) {  // escape: never mind
                set(.shortcut(Shortcut(event)))
            }
            stop()
            return nil  // the key is taken here, and does nothing else
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
