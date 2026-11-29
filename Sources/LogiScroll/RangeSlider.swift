// A slider with two handles, for a range: the system has none.

import AppKit
import SwiftUI

/// Drawn after the system's small slider: a track, coloured between the handles,
/// and two round handles on it.
final class RangeSliderView: NSView {
    var low = 0.0 { didSet { needsDisplay = true } }
    var high = 1.0 { didSet { needsDisplay = true } }
    var range = 0.0...1.0
    var gap = 0.0  // the least the handles may be apart
    var changed: (Double, Double) -> Void = { _, _ in }
    private var held: Bool?  // the handle being dragged: true = the upper one

    private let knob = 19.0    // a handle's width: like the system's, wider than it is high
    private let knobHigh = 14.0
    private var span: Double { max(bounds.width - knob, 1) }

    // A drag here moves a handle, not the window.
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Where a value's handle has its centre.
    private func place(_ value: Double) -> Double {
        knob / 2 + (value - range.lowerBound) / (range.upperBound - range.lowerBound) * span
    }

    private func value(at x: Double) -> Double {
        let part = min(max((x - knob / 2) / span, 0), 1)
        return range.lowerBound + part * (range.upperBound - range.lowerBound)
    }

    override func draw(_ dirtyRect: NSRect) {
        let middle = bounds.midY
        let track = NSRect(x: 0, y: middle - 2, width: bounds.width, height: 4)
        NSColor.labelColor.withAlphaComponent(0.12).setFill()
        NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()
        NSColor.controlAccentColor.setFill()
        NSBezierPath(roundedRect: NSRect(x: place(low), y: middle - 2,
                                         width: place(high) - place(low), height: 4),
                     xRadius: 2, yRadius: 2).fill()
        for value in [low, high] {
            let circle = NSBezierPath(roundedRect: NSRect(x: place(value) - knob / 2,
                                                          y: middle - knobHigh / 2,
                                                          width: knob, height: knobHigh),
                                      xRadius: knobHigh / 2, yRadius: knobHigh / 2)
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
            shadow.shadowBlurRadius = 1.5
            shadow.shadowOffset = NSSize(width: 0, height: -0.5)
            shadow.set()
            NSColor.white.setFill()
            circle.fill()
            NSGraphicsContext.restoreGraphicsState()
            NSColor.black.withAlphaComponent(0.12).setStroke()
            circle.lineWidth = 0.5
            circle.stroke()
        }
    }

    override func mouseDown(with event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x
        // The nearer handle is taken; between two as near, the one on the pointer's side.
        let (toLow, toHigh) = (abs(x - place(low)), abs(x - place(high)))
        held = toLow == toHigh ? x > place(high) : toHigh < toLow
        move(to: x)
    }

    override func mouseDragged(with event: NSEvent) {
        move(to: convert(event.locationInWindow, from: nil).x)
    }

    override func mouseUp(with event: NSEvent) {
        held = nil
    }

    /// Put the handle being dragged at x, as far as the other one lets it go.
    private func move(to x: Double) {
        guard let held else { return }
        if held {
            high = max(value(at: x), low + gap)
        } else {
            low = min(value(at: x), high - gap)
        }
        changed(low, high)
    }
}

struct RangeSlider: NSViewRepresentable {
    @Binding var low: Double
    @Binding var high: Double
    let range: ClosedRange<Double>
    let gap: Double
    let changed: () -> Void

    func makeNSView(context: Context) -> RangeSliderView {
        RangeSliderView()
    }

    func updateNSView(_ view: RangeSliderView, context: Context) {
        view.range = range
        view.gap = gap
        view.low = low
        view.high = high
        view.changed = { low, high in
            self.low = low
            self.high = high
            changed()
        }
    }
}
