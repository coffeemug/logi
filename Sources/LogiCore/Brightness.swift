// The brightness of a monitor that is plugged in.
//
// The brightness keys the side wheel presses are taken by the system to be the
// laptop's own, and change the laptop's display whatever else is connected. A
// monitor's brightness is set directly instead, through the system's own display
// services: which work for the monitors the system itself can dim (Apple's, and
// those made to be driven like them), and not for others.

import AppKit

/// The display services, which are not public: found by name when first wanted.
private struct DisplayServices {
    typealias Can = @convention(c) (CGDirectDisplayID) -> Bool
    typealias Get = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    typealias Set = @convention(c) (CGDirectDisplayID, Float) -> Int32

    let can: Can, get: Get, set: Set

    static let shared: DisplayServices? = {
        guard let library = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices",
                                   RTLD_NOW),
              let can = dlsym(library, "DisplayServicesCanChangeBrightness"),
              let get = dlsym(library, "DisplayServicesGetBrightness"),
              let set = dlsym(library, "DisplayServicesSetBrightness") else { return nil }
        return DisplayServices(can: unsafeBitCast(can, to: Can.self), get: unsafeBitCast(get, to: Get.self),
                               set: unsafeBitCast(set, to: Set.self))
    }()
}

enum MonitorBrightness {
    static let steps = 64  // from dark to full: as many as the keys have, pressed with option and shift

    /// The monitor whose brightness the side wheel changes: one that is plugged in
    /// and can be dimmed, the one the pointer is on if there are several. nil if
    /// there is none: then it is the laptop's display, by the keys.
    static func monitor() -> CGDirectDisplayID? {
        guard let services = DisplayServices.shared else { return nil }
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return nil }
        let monitors = ids.prefix(Int(count)).filter { CGDisplayIsBuiltin($0) == 0 && services.can($0) }
        if monitors.count > 1, let pointer = CGEvent(source: nil)?.location,
           let under = monitors.first(where: { CGDisplayBounds($0).contains(pointer) }) {
            return under
        }
        return monitors.first
    }

    /// One step up or down. False if it couldn't be done.
    static func step(_ display: CGDirectDisplayID, up: Bool) -> Bool {
        guard let services = DisplayServices.shared else { return false }
        var now: Float = 0
        guard services.get(display, &now) == 0 else { return false }
        // To the next step, from wherever it is.
        let at = (Double(now) * Double(steps)).rounded() + (up ? 1 : -1)
        let next = Float(min(max(at / Double(steps), 0), 1))
        guard services.set(display, next) == 0 else { return false }
        show(display, next)
        return true
    }

    /// The system's own display of the brightness, on that monitor, if it will show it.
    private static func show(_ display: CGDirectDisplayID, _ brightness: Float) {
        DispatchQueue.main.async {
            typealias Show = @convention(c) (AnyObject, Selector, Int64, UInt32, UInt32, UInt32, UInt32, UInt32, Bool) -> Void
            _ = dlopen("/System/Library/PrivateFrameworks/OSD.framework/OSD", RTLD_NOW)
            let selector = NSSelectorFromString(
                "showImage:onDisplayID:priority:msecUntilFade:filledChiclets:totalChiclets:locked:")
            guard let type = NSClassFromString("OSDManager") as? NSObject.Type,
                  let manager = type.perform(NSSelectorFromString("sharedManager"))?.takeUnretainedValue(),
                  manager.responds(to: selector),
                  let method = class_getInstanceMethod(object_getClass(manager), selector) else { return }
            let show = unsafeBitCast(method_getImplementation(method), to: Show.self)
            // Image 1 is the brightness.
            show(manager, selector, 1, display, 0x1F4, 1000,
                 UInt32((brightness * Float(steps)).rounded()), UInt32(steps), false)
        }
    }
}
