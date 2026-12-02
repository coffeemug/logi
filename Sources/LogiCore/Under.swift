// The window under the pointer: a wheel that is spinning scrolls the window it
// began in, and nothing at all once the pointer has been moved off it.

import CoreGraphics
import Foundation

/// Says which window the pointer is over.
public protocol WindowProbe {
    /// The window's number; 0 if the pointer is over none; nil if that can't be told.
    func window() -> Int?
}

/// Asks the window server: the frontmost ordinary window whose frame the pointer is in.
public final class CGWindowProbe: WindowProbe {
    public init() {}

    public func window() -> Int? {
        guard let pointer = CGEvent(source: nil)?.location,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        for window in windows {  // front to back
            // Only ordinary windows: the menu bar, the Dock and overlays are looked past.
            guard (window[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let box = window[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: box as CFDictionary),
                  bounds.contains(pointer),
                  let number = window[kCGWindowNumber as String] as? NSNumber else { continue }
            return number.intValue
        }
        return 0
    }
}

/// Keeps asking a probe, on a thread of its own, for as long as a wheel is turning:
/// the asking takes a moment, and a wheel's thread mustn't wait for it.
public final class WindowWatcher: @unchecked Sendable {
    static let every = 0.015    // how often the probe is asked while a wheel turns (seconds)
    static let linger = 0.5     // which is for this long after it last did
    static let fresh = 0.2      // an answer older than this isn't gone by

    private let probe: WindowProbe
    private let condition = NSCondition()
    private var wanted = -1.0   // when a wheel last turned
    private var answer: (window: Int?, at: Double) = (nil, -1)
    private var stopped = false

    public init(probe: WindowProbe) {
        self.probe = probe
    }

    /// A wheel is turning: which window the pointer is over is wanted.
    public func touch(now: Double) {
        condition.lock()
        wanted = now
        condition.signal()
        condition.unlock()
    }

    /// The window the pointer is over, as far as is known now: nil if it isn't.
    public func window(now: Double) -> Int? {
        condition.lock()
        defer { condition.unlock() }
        return now - answer.at > WindowWatcher.fresh ? nil : answer.window
    }

    /// Take an answer from the probe now. The thread does this; tests do it themselves.
    public func ask(now: Double) {
        let window = probe.window()
        condition.lock()
        answer = (window, now)
        condition.unlock()
    }

    func start() {
        Thread { [self] in
            while true {
                condition.lock()
                while !stopped && monotonic() - wanted > WindowWatcher.linger {
                    condition.wait()
                }
                let done = stopped
                condition.unlock()
                if done { return }
                ask(now: monotonic())
                Thread.sleep(forTimeInterval: WindowWatcher.every)
            }
        }.start()
    }

    func stop() {
        condition.lock()
        stopped = true
        condition.signal()
        condition.unlock()
    }
}
