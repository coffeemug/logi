// The ends of what is being scrolled: finding out that the page under the pointer
// is at its top or bottom, so that a wheel still turning needn't go on pushing it.

import ApplicationServices
import Foundation

/// An end of a page.
public enum PageEnd {
    case top, bottom
}

/// What is known of where the page under the pointer is.
public enum Look: Equatable {
    case notAsked             // nothing recent: no wheel has been turning
    case cantTell             // asked, and what is under the pointer doesn't say
    case at(Set<PageEnd>)     // the ends it is at; none = somewhere in between
}

/// Says which ends the page under the pointer is at.
public protocol PageProbe {
    /// None if it is somewhere in between; nil if that can't be told.
    func ends() -> Set<PageEnd>?
    /// How tall what shows of that page is, in points, as of the last answer. nil if
    /// that isn't known.
    var height: Double? { get }
}

/// Asks the app under the pointer, through the Accessibility API: the scroll area
/// the pointer is over has a scroll bar, and the bar says where the page is, from 0
/// at the top to 1 at the bottom.
///
/// Not everything that scrolls says so. A pane that scrolls inside a web page is
/// often not a scroll area to the API at all, and then the answer is about the page
/// around it, or there is none.
public final class AXPageProbe: PageProbe {
    private let system = AXUIElementCreateSystemWide()
    private let me = getpid()
    // Finding the scroll bar takes a call to the app for every element on the way
    // up to it. So it is kept, for as long as the pointer stays where it was.
    private var bar: AXUIElement?
    public private(set) var height: Double?  // of the scroll area the bar is in
    private var point = CGPoint.zero
    private var found = 0.0

    public init() {
        AXUIElementSetMessagingTimeout(system, 0.2)  // an app that is busy mustn't hold this up for long
    }

    public func ends() -> Set<PageEnd>? {
        guard let pointer = CGEvent(source: nil)?.location else { return nil }
        let now = monotonic()
        if bar == nil || abs(pointer.x - point.x) > 2 || abs(pointer.y - point.y) > 2 || now - found > 2 {
            (bar, point, found) = (scrollBar(at: pointer), pointer, now)
        }
        guard let bar, let value = attribute(bar, kAXValueAttribute) as? NSNumber else {
            (self.bar, height) = (nil, nil)
            return nil
        }
        // A page pulled past its end reads beyond 0 or 1.
        let at = value.doubleValue
        return at <= 0 ? [.top] : at >= 1 ? [.bottom] : []
    }

    private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    /// True if the window the pointer is over is one of this app's own. Those are
    /// never asked about: the question would be answered in this process, on this
    /// thread, by views that are only safe to touch on the main one.
    private func ownWindow(at point: CGPoint) -> Bool {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [[String: Any]]
        else { return false }
        for window in windows {  // front to back
            guard let box = window[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: box as CFDictionary),
                  bounds.contains(point) else { continue }
            if (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == me { return true }
            // Another app's ordinary window is in front here. Anything else over
            // the point (the menu bar, an overlay) is looked past.
            if (window[kCGWindowLayer as String] as? NSNumber)?.intValue == 0 { return false }
        }
        return false
    }

    /// The up-and-down scroll bar of the scroll area the point is in. nil if the
    /// nearest scroll area has none: what scrolls there can't be asked where it is.
    private func scrollBar(at point: CGPoint) -> AXUIElement? {
        height = nil
        if ownWindow(at: point) { return nil }
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &found) == .success
        else { return nil }
        var element = found
        for _ in 0..<50 {
            guard let at = element else { return nil }
            var pid: pid_t = 0
            if AXUIElementGetPid(at, &pid) == .success, pid == me { return nil }
            if attribute(at, kAXRoleAttribute) as? String == kAXScrollAreaRole as String {
                guard let bar = attribute(at, kAXVerticalScrollBarAttribute),
                      CFGetTypeID(bar) == AXUIElementGetTypeID() else { return nil }
                var size = CGSize.zero
                if let value = attribute(at, kAXSizeAttribute), CFGetTypeID(value) == AXValueGetTypeID(),
                   AXValueGetValue(value as! AXValue, .cgSize, &size), size.height > 0 {
                    height = Double(size.height)
                }
                return (bar as! AXUIElement)
            }
            guard let parent = attribute(at, kAXParentAttribute),
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else { return nil }
            element = (parent as! AXUIElement)
        }
        return nil
    }
}

/// Keeps asking a probe, on a thread of its own, for as long as a wheel is turning:
/// the asking can take a while, and a wheel's thread mustn't wait for it.
public final class EdgeWatcher: @unchecked Sendable {
    static let every = 0.01     // how often the probe is asked while a wheel turns (seconds)
    static let linger = 0.5     // which is for this long after it last did
    static let fresh = 0.3      // an answer older than this isn't gone by

    private let probe: PageProbe
    private let condition = NSCondition()
    private var wanted = -1.0   // when a wheel last turned
    private var answer: (ends: Set<PageEnd>?, height: Double?, at: Double) = (nil, nil, -1)
    private var stopped = false

    public init(probe: PageProbe) {
        self.probe = probe
    }

    /// A wheel is turning: where the page is is wanted.
    public func touch(now: Double) {
        condition.lock()
        wanted = now
        condition.signal()
        condition.unlock()
    }

    /// What is known now of where the page is.
    public func look(now: Double) -> Look {
        condition.lock()
        defer { condition.unlock() }
        if now - answer.at > EdgeWatcher.fresh { return .notAsked }
        return answer.ends.map { .at($0) } ?? .cantTell
    }

    /// How tall what shows of that page is, in points, if that is known now.
    public func height(now: Double) -> Double? {
        condition.lock()
        defer { condition.unlock() }
        return now - answer.at > EdgeWatcher.fresh ? nil : answer.height
    }

    /// Take an answer from the probe now. The thread does this; tests do it themselves.
    public func ask(now: Double) {
        let ends = probe.ends()
        let height = probe.height
        condition.lock()
        answer = (ends, height, now)
        condition.unlock()
    }

    func start() {
        Thread { [self] in
            while true {
                condition.lock()
                while !stopped && monotonic() - wanted > EdgeWatcher.linger {
                    condition.wait()
                }
                let done = stopped
                condition.unlock()
                if done { return }
                ask(now: monotonic())
                Thread.sleep(forTimeInterval: EdgeWatcher.every)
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
