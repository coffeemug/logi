// A mouse's buttons, other than the two main ones: what pressing each does.

import CoreGraphics
import Foundation

/// A key, with the modifier keys held with it, to be pressed as a keyboard would.
public struct Shortcut: Equatable {
    public static let modifiers: UInt64 = 0x1E0000  // shift, control, option, command: as in an event's flags

    public var key: Int       // the key's code
    public var flags: UInt64  // which of the modifiers
    public var label: String  // as shown: "⌘K"

    public init(key: Int, flags: UInt64, label: String) {
        self.key = key
        self.flags = flags & Shortcut.modifiers
        self.label = label
    }
}

/// What pressing a button does.
public enum Action: Equatable {
    case own        // what the mouse and the system make of it, left alone
    case nothing
    case ratchet    // the wheel's ratchet, on and off
    case side       // what the side wheel does: the next of its modes
    case shortcut(Shortcut)

    /// As kept in the settings file.
    var saved: Any {
        switch self {
        case .own: return "own"
        case .nothing: return "nothing"
        case .ratchet: return "ratchet"
        case .side: return "side"
        case .shortcut(let s): return ["key": s.key, "flags": Int(s.flags), "label": s.label]
        }
    }

    init?(saved: Any?) {
        switch saved {
        case let name as String:
            switch name {
            case "own": self = .own
            case "nothing": self = .nothing
            case "ratchet": self = .ratchet
            case "side": self = .side
            default: return nil
            }
        case let keys as [String: Any]:
            guard let key = keys["key"] as? NSNumber, let flags = keys["flags"] as? NSNumber else { return nil }
            self = .shortcut(Shortcut(key: key.intValue, flags: flags.uint64Value,
                                      label: keys["label"] as? String ?? "key \(key.intValue)"))
        default:
            return nil
        }
    }
}

/// A button that can be given something to do.
public enum Button: String, CaseIterable, Identifiable {
    case ratchet    // the one behind the wheel
    case thumb      // the one under the thumb
    case middle     // the wheel, pressed
    case back, forward
    case tap        // a tap on the side wheel

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .ratchet: return "Ratchet button"
        case .thumb: return "Thumb button"
        case .middle: return "Wheel click"
        case .back: return "Back button"
        case .forward: return "Forward button"
        case .tap: return "Side wheel tap"
        }
    }

    /// The mouse's name for it (HID++ control ID). A tap on the side wheel is no
    /// button to the mouse: the side wheel reports it.
    var control: Int? {
        switch self {
        case .middle: return 0x52
        case .back: return 0x53
        case .forward: return 0x56
        case .thumb: return 0xC3
        case .ratchet: return 0xC4
        case .tap: return nil
        }
    }

    /// What it does until it is given something else to.
    public var usual: Action {
        switch self {
        case .ratchet, .middle, .back, .forward: return .own
        case .thumb: return .side
        case .tap: return .nothing
        }
    }

    /// What it can be picked to do, other than press a shortcut, on a mouse with a
    /// side wheel or without: the usual first.
    public func choices(sideWheel: Bool) -> [Action] {
        var all: [Action]
        switch self {
        case .ratchet: all = [.own, .side, .nothing]  // its own is to switch the ratchet
        case .thumb: all = [.side, .ratchet, .nothing]
        case .middle, .back, .forward: all = [.own, .ratchet, .side, .nothing]
        case .tap: all = [.nothing, .ratchet, .side]
        }
        if !sideWheel { all.removeAll { $0 == .side } }
        return all
    }

    /// What an action is called, for this button.
    public func title(_ action: Action) -> String {
        switch action {
        case .own:
            switch self {
            case .ratchet: return "Toggle ratchet"
            case .middle: return "Middle click"
            case .back: return "Back"
            case .forward: return "Forward"
            case .thumb, .tap: return "Default"
            }
        case .nothing: return "Do nothing"
        case .ratchet: return "Toggle ratchet"
        case .side: return "Switch side wheel mode"
        case .shortcut(let shortcut): return shortcut.label
        }
    }

    /// True if the mouse must send its presses here, and not act on them itself.
    func diverted(for action: Action) -> Bool { action != .own }
}

/// Actions for buttons, as kept in the settings file, and back.
func savedActions(_ actions: [Button: Action]) -> [String: Any] {
    Dictionary(uniqueKeysWithValues: actions.map { ($0.key.rawValue, $0.value.saved) })
}

func actions(saved: Any?, for buttons: [Button], sideWheel: Bool) -> [Button: Action] {
    let kept = saved as? [String: Any] ?? [:]
    var all: [Button: Action] = [:]
    for button in buttons {
        var action = Action(saved: kept[button.rawValue]) ?? button.usual
        // Only what that button can do on this mouse.
        if case .shortcut = action {} else if !button.choices(sideWheel: sideWheel).contains(action) {
            action = button.usual
        }
        all[button] = action
    }
    return all
}

/// Where a button's shortcut goes.
public protocol KeyOutput {
    func key(_ shortcut: Shortcut, down: Bool)
}

/// Presses it, as a keyboard would.
public final class SystemKeys: KeyOutput {
    public init() {}

    public func key(_ shortcut: Shortcut, down: Bool) {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(shortcut.key),
                                  keyDown: down) else { return }
        event.flags = CGEventFlags(rawValue: shortcut.flags)
        event.post(tap: .cghidEventTap)
    }
}
