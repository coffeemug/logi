// The settings window: a list of pages down the left (General, then one for each
// connected mouse), and the page picked on the right.

import AppKit
import LogiCore
import SwiftUI

let savingShown = 0.5  // the "Saving..." note stays up at least this long (seconds)

/// What a mouse's page shows, and the mouse it is for.
final class MousePage: ObservableObject, Identifiable {
    let mouse: Mouse
    @Published var force: Double
    @Published var hires: Bool
    @Published var dpiAt: Double  // the place of the DPI in the mouse's list of them
    @Published var side: SideMode  // what the side wheel does
    @Published var actions: [LogiCore.Button: Action]  // what each button does
    @Published var note = ""
    private var shownUntil = 0.0
    private let store: Store

    var id: String { mouse.name }

    init(_ mouse: Mouse, store: Store) {
        self.mouse = mouse
        self.store = store
        force = Double(mouse.force)
        hires = mouse.hires
        dpiAt = Double(mouse.dpi.flatMap { mouse.dpis.firstIndex(of: $0) } ?? 0)
        side = mouse.side
        actions = mouse.actions
        forceChanged()
    }

    /// A setting was changed: it goes to the mouse, and is kept for when the mouse
    /// has forgotten it.
    private func saving(_ change: [String: Any]) {
        mouse.saving = true  // the mouse's thread sends the change to the mouse
        shownUntil = monotonic() + savingShown
        store.saveMouse(mouse.id, name: mouse.name, change)
    }

    var forceValue: Int { Int(force.rounded()) }

    var forceText: String {
        forceValue == 0 ? "free-spin" : mouse.tunable ? "\(forceValue)%" : "ratchet"
    }

    func forceChanged() {
        if !mouse.tunable {
            // The ratchet is only on or off: the slider has just its two ends.
            force = force >= 50 ? 100 : 0
        }
        if mouse.force != forceValue {
            mouse.force = forceValue
            saving(["force": forceValue])
        }
    }

    func hiresChanged() {
        if mouse.hires != hires {
            mouse.hires = hires
            saving(["hires": hires])
        }
    }

    var dpiValue: Int {
        mouse.dpis[min(max(Int(dpiAt.rounded()), 0), mouse.dpis.count - 1)]
    }

    func dpiChanged() {
        if mouse.dpi != dpiValue {
            mouse.dpi = dpiValue
            saving(["dpi": dpiValue])
        }
    }

    /// The side wheel's mode isn't sent to the mouse: the app acts on it. It is kept
    /// like the mouse's own settings.
    func sideChanged() {
        if mouse.side != side {
            mouse.side = side
            store.saveMouse(mouse.id, name: mouse.name, ["side": side.rawValue])
        }
    }

    /// A button was given something to do. Whether its presses come to the app is
    /// then set in the mouse; what it does is kept like the mouse's own settings.
    func set(_ button: LogiCore.Button, _ action: Action) {
        guard actions[button] != action else { return }
        actions[button] = action
        mouse.actions = actions
        saving(["buttons": mouse.savedButtons])
    }

    /// Show or clear the "Saving..." note, and keep up with the buttons, which turn
    /// the ratchet on and off and change what the side wheel does.
    func poll() {
        if side != mouse.side { side = mouse.side }
        let text = mouse.saving || monotonic() < shownUntil ? "Saving\u{2026}" : ""
        if note != text { note = text }
        if forceValue != mouse.force { force = Double(mouse.force) }
    }
}

/// What the window shows. The controller's threads change the settings object; this
/// keeps up with it, and passes on what is changed here.
final class PanelModel: ObservableObject {
    static let generalPage = "General"

    let settings: LogiCore.Settings
    @Published var ratio: Double
    @Published var smooth: Double
    @Published var floor: Double
    @Published var trail: Double  // the slider's last step past the range means no limit
    @Published var invert: Bool
    @Published var slowAtEnd: Bool
    @Published var endStretch: Double    // for a slow wheel,
    @Published var endStretchTo: Double  // and for a fast one
    @Published var endSpeedFrom: Double  // in cm/s: up to where a wheel is a slow one,
    @Published var endSpeedTo: Double    // and from where a fast one
    @Published var endSpeed: Double  // in cm/s; the slider's last step past the range means no limit
    @Published var accel: AccelMode
    @Published var both: Curve    // the acceleration when it is the same both ways,
    @Published var away: Curve    // and when it isn't: flicking away from the hand,
    @Published var toward: Curve  // and towards it
    @Published var stats = ""
    @Published var mice: [MousePage] = []  // in name order
    @Published var picked = PanelModel.generalPage
    @Published var isOn: Bool
    @Published var summary: String
    private let onToggle: ((Bool) -> Void)?
    private let summaryProvider: (() -> String)?
    private var last: General  // the values last shown; what differs later gets saved
    private var version = -1   // the list of mice the window shows
    private var timer: Timer?

    init(settings: LogiCore.Settings, isOn: Bool = true,
         summary: (() -> String)? = nil, onToggle: ((Bool) -> Void)? = nil) {
        self.settings = settings
        self.isOn = isOn
        self.summaryProvider = summary
        self.onToggle = onToggle
        self.summary = summary?() ?? PanelModel.fallbackSummary(isOn: isOn, settings: settings)
        let general = settings.general
        ratio = general.ratio
        smooth = general.smooth
        floor = general.floor
        trail = general.trail != 0 ? general.trail : trailRange.upperBound + 1
        invert = general.invert
        slowAtEnd = general.slowAtEnd
        endStretch = general.endStretch
        endStretchTo = general.endStretchTo
        endSpeedFrom = general.endSpeedFrom / 10
        endSpeedTo = general.endSpeedTo / 10
        endSpeed = (general.endSpeed >= 0 ? general.endSpeed : endSpeedRange.upperBound + 50) / 10
        accel = general.accel
        both = general.both
        away = general.away
        toward = general.toward
        last = general
    }

    /// Keep up with the controller, while the popover is open.
    func start() {
        stop()
        last = apply()
        poll()
        let timer = Timer(timeInterval: 0.033, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(timer, forMode: .common)  // also while a slider is being dragged
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func setOn(_ on: Bool) {
        guard isOn != on else { return }
        isOn = on
        onToggle?(on)
        syncSummary()
    }

    func syncStatus(isOn: Bool? = nil) {
        if let isOn, self.isOn != isOn {
            self.isOn = isOn
        }
        syncSummary()
    }

    private func syncSummary() {
        let next = summaryProvider?() ?? PanelModel.fallbackSummary(isOn: isOn, settings: settings)
        if summary != next { summary = next }
    }

    private static func fallbackSummary(isOn: Bool, settings: LogiCore.Settings) -> String {
        if !isOn { return "Off" }
        let names = settings.mice.mice.keys.sorted()
        return names.isEmpty ? "Looking for mice\u{2026}" : names.joined(separator: ", ")
    }

    /// What the General page says, as settings.
    var general: General {
        var g = General()
        g.ratio = ((ratio / 0.05).rounded() * 0.05 * 100).rounded() / 100
        g.smooth = smooth.rounded()
        let trail = (self.trail * 2).rounded() / 2  // steps of half a millimetre
        g.trail = trail <= trailRange.upperBound ? trail : 0  // the last step: no limit
        g.floor = floor.rounded()
        g.invert = invert
        g.slowAtEnd = slowAtEnd
        g.endStretch = (endStretch / 10).rounded() * 10
        g.endStretchTo = max((endStretchTo / 10).rounded() * 10, g.endStretch)
        let endSpeed = (self.endSpeed / 5).rounded() * 50  // steps of 5 cm/s, kept in mm/s
        g.endSpeed = endSpeed <= endSpeedRange.upperBound ? endSpeed : -1  // the last step: no limit
        g.endSpeedFrom = (endSpeedFrom / 5).rounded() * 50
        g.endSpeedTo = max((endSpeedTo / 5).rounded() * 50, g.endSpeedFrom)
        g.accel = accel
        (g.both, g.away, g.toward) = (rounded(both), rounded(away), rounded(toward))
        return g
    }

    var ratioText: String { String(format: "\u{00d7}%.2f", general.ratio) }
    var smoothText: String { general.smooth != 0 ? String(format: "%.0f ms", general.smooth) : "off" }
    var trailText: String { general.trail != 0 ? String(format: "%g mm", general.trail) : "no limit" }
    /// A curve as the sliders have it, in the steps they go by.
    private func rounded(_ curve: Curve) -> Curve {
        var c = curve
        c.from = (c.from / accelGap).rounded() * accelGap
        c.to = (c.to / accelGap).rounded() * accelGap
        c.gain = (c.gain * 10).rounded() / 10
        return c
    }

    func speedText(_ curve: Curve) -> String {
        let c = rounded(curve)
        return String(format: "%g\u{2013}%g", c.from, c.to)
    }

    func gainText(_ curve: Curve) -> String { String(format: "\u{00d7}%.1f", rounded(curve).gain) }

    var endStretchText: String { String(format: "%.0f\u{2013}%.0f", general.endStretch, general.endStretchTo) }
    var endRampText: String {
        String(format: "%.0f\u{2013}%.0f", general.endSpeedFrom / 10, general.endSpeedTo / 10)
    }
    var endSpeedText: String {
        general.endSpeed >= 0 ? String(format: "%.0f", general.endSpeed / 10) : "no limit"
    }

    var floorText: String { general.floor != 0 ? String(format: "%.0f ms", general.floor) : "none" }

    /// Pass what the General page says on to the settings; returns it.
    @discardableResult
    private func apply() -> General {
        let g = general
        settings.general = g
        return g
    }

    /// Something on the General page was changed: apply it, and save it.
    func changed() {
        let g = apply()
        let changes = g.changes(from: last)
        last = g
        if !changes.isEmpty {
            settings.store.save(changes)
        }
    }

    /// Keep up with the controller.
    private func poll() {
        if settings.version != version {  // a mouse has come or gone
            let (version, now) = settings.mice
            self.version = version
            var pages = mice.filter { now[$0.mouse.name] === $0.mouse }
            for (name, mouse) in now where !pages.contains(where: { $0.mouse.name == name }) {
                pages.append(MousePage(mouse, store: settings.store))
            }
            mice = pages.sorted { $0.mouse.name < $1.mouse.name }
            if picked != PanelModel.generalPage && !mice.contains(where: { $0.id == picked }) {
                picked = PanelModel.generalPage
            }
            syncSummary()
        }
        for page in mice {
            page.poll()
        }
        let f = settings.figures
        let text = "\(settings.active ?? "no mouse has scrolled yet")\n"
            + String(format: "wheel speed    %5.1f rot/s\n", f.speed)
            + String(format: "gain           %5.2f\u{00d7} now\n", settings.gainNow)
            + String(format: "page speed     %5.0f cm/s\n", settings.pageSpeedNow / 10)
            + String(format: "smoothing      %5.0f ms now\n", settings.smoothNow * 1000)
            + String(format: "page trails by %5.1f mm\n", settings.trailing)
            + String(format: "last movement  %5.1f rot/s peak\n", f.peak)
            + String(format: "               %5.2f rotations in %.1f s", f.rotations, f.seconds)
        if stats != text { stats = text }
    }
}

// ---------------------------------------------------------------- views

/// A group of settings, as System Settings shows them: rows on a rounded, faintly
/// tinted ground, with a hairline between one row and the next.
struct Card: View {
    let rows: [AnyView]
    var joined: Set<Int> = []  // the rows with no line between them and the row above

    init<A: View>(_ a: A) { rows = [AnyView(a)] }
    init<A: View, B: View>(_ a: A, _ b: B) { rows = [AnyView(a), AnyView(b)] }
    init(rows: [AnyView], joined: Set<Int> = []) {
        self.rows = rows
        self.joined = joined
    }

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { at, row in
                if at > 0 && !joined.contains(at) {
                    Divider().padding(.horizontal, 12)
                }
                row.padding(.horizontal, 12)
                    .frame(minHeight: 38)
            }
        }
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color.primary.opacity(0.045)))
    }
}

/// A row with a name on the left and a control on the right.
struct Row<Control: View>: View {
    let name: String
    @ViewBuilder let control: () -> Control

    var body: some View {
        HStack(spacing: 10) {
            Text(name)
            Spacer(minLength: 12)
            control()
        }
    }
}

/// A row with a slider, and what the slider is at.
struct SliderRow: View {
    let name: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let text: String
    let changed: () -> Void

    var body: some View {
        Row(name: name) {
            Slider(value: Binding(get: { value }, set: { value = $0; changed() }), in: range)
                .controlSize(.small)
                .frame(width: 180)
            Text(text)
                .monospacedDigit()
                .foregroundColor(.secondary)
                .frame(width: 62, alignment: .trailing)
        }
    }
}

/// A row with a switch.
struct ToggleRow: View {
    let name: String
    @Binding var isOn: Bool
    let changed: () -> Void

    var body: some View {
        Row(name: name) {
            Toggle("", isOn: Binding(get: { isOn }, set: { isOn = $0; changed() }))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
        }
    }
}

struct GeneralView: View {
    @ObservedObject var model: PanelModel

    /// The row that says whether the scrolling accelerates, and whether the same both ways.
    private var mode: AnyView {
        AnyView(Row(name: "Scrolling acceleration") {
            Picker("", selection: Binding(get: { model.accel },
                                          set: { model.accel = $0; model.changed() })) {
                ForEach(AccelMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .labelsHidden()
            .fixedSize()
        })
    }

    /// A row with a slider of two handles, and what they are at.
    private func rangeRow(_ name: String, low: Binding<Double>, high: Binding<Double>,
                          range: ClosedRange<Double>, gap: Double, text: String) -> AnyView {
        AnyView(Row(name: name) {
            RangeSlider(low: low, high: high, range: range, gap: gap, changed: model.changed)
                .frame(width: 180, height: 18)
            Text(text)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .foregroundColor(.secondary)
                .frame(width: 62, alignment: .trailing)
        })
    }

    /// The rows that set an acceleration: the wheel speeds it works between, and its gain.
    private func rows(_ curve: Binding<Curve>) -> [AnyView] {
        [rangeRow("Speed, rot/s", low: curve.from, high: curve.to, range: accelRange,
                  gap: accelGap, text: model.speedText(curve.wrappedValue)),
         AnyView(SliderRow(name: "Gain", value: curve.gain, range: gainRange,
                           text: model.gainText(curve.wrappedValue), changed: model.changed))]
    }

    /// A row that says what the rows below it are for.
    private func caption(_ text: String) -> AnyView {
        AnyView(Text(text)
            .font(.callout)
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading))
    }

    /// The acceleration, all of it: one curve, or one for each way the wheel is flicked.
    private var acceleration: [AnyView] {
        switch model.accel {
        case .off: return [mode]
        case .same: return [mode] + rows($model.both)
        case .split:
            return [mode, caption("Flicking the wheel toward you")] + rows($model.toward)
                + [caption("Flicking the wheel away from you")] + rows($model.away)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Card(SliderRow(name: "Scrolling speed", value: $model.ratio, range: ratioRange,
                           text: model.ratioText, changed: model.changed),
                 ToggleRow(name: "Invert direction", isOn: $model.invert, changed: model.changed))
            // The ends of a page, as a rubber band. How far it stretches, and how fast
            // at most, go with the switch above them: no lines between them.
            Card(rows: [
                AnyView(ToggleRow(name: "Page edge bounce", isOn: $model.slowAtEnd,
                                  changed: model.changed)),
            ] + (model.slowAtEnd ? [
                rangeRow("Stretch, ms", low: $model.endStretch, high: $model.endStretchTo,
                         range: endStretchRange, gap: 0, text: model.endStretchText),
                rangeRow("Speed, cm/s", low: $model.endSpeedFrom, high: $model.endSpeedTo,
                         range: endRampRange.lowerBound / 10...endRampRange.upperBound / 10,
                         gap: 0, text: model.endRampText),
                AnyView(SliderRow(name: "Speed cap, cm/s", value: $model.endSpeed,
                                  range: endSpeedRange.lowerBound / 10...(endSpeedRange.upperBound + 50) / 10,
                                  text: model.endSpeedText, changed: model.changed)),
            ] : []), joined: [1, 2, 3])
            // A gain goes with the speeds above it, and both with what says which way
            // they are for: no lines between them.
            Card(rows: acceleration, joined: model.accel == .same ? [2] : [2, 3, 5, 6])
            Card(rows: [
                AnyView(SliderRow(name: "Smoothing", value: $model.smooth, range: smoothRange,
                                  text: model.smoothText, changed: model.changed)),
                AnyView(SliderRow(name: "Smoothing floor", value: $model.floor, range: floorRange,
                                  text: model.floorText, changed: model.changed)),
                AnyView(SliderRow(name: "Trail", value: $model.trail,
                                  range: trailRange.lowerBound...(trailRange.upperBound + 1),
                                  text: model.trailText, changed: model.changed)),
            ])
            Card(Text(model.stats)
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 10))
        }
    }
}

/// A mouse's page, with what that mouse has: the force and the wheel's resolution,
/// what its side wheel does, and the pointer's DPI.
struct MouseView: View {
    @ObservedObject var page: MousePage

    /// The row that says what a button does.
    private func row(_ button: LogiCore.Button) -> AnyView {
        AnyView(Row(name: button.title) {
            ActionPicker(button: button,
                         choices: button.choices(sideWheel: page.mouse.hasSideWheel),
                         action: page.actions[button] ?? button.usual) {
                page.set(button, $0)
            }
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Card(SliderRow(name: "Force", value: $page.force, range: 0...100,
                           text: page.forceText, changed: page.forceChanged),
                 Row(name: "Scroll resolution") {
                     Picker("", selection: Binding(get: { page.hires },
                                                   set: { page.hires = $0; page.hiresChanged() })) {
                         Text("Low").tag(false)
                         Text("High").tag(true)
                     }
                     .pickerStyle(.segmented)
                     .labelsHidden()
                     .fixedSize()
                 })
            if !page.mouse.dpis.isEmpty {
                Card(SliderRow(name: "DPI", value: $page.dpiAt,
                               range: 0...Double(max(page.mouse.dpis.count - 1, 1)),
                               text: String(page.dpiValue), changed: page.dpiChanged))
            }
            if page.mouse.hasSideWheel {
                // What turning the side wheel does, and with it what a tap on it does.
                Card(rows: [AnyView(Row(name: "Side wheel") {
                    Picker("", selection: Binding(get: { page.side },
                                                  set: { page.side = $0; page.sideChanged() })) {
                        ForEach(SideMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                })] + (page.mouse.buttons.contains(.tap) ? [row(.tap)] : []))
            }
            // The buttons, in groups: those on the wheel, and those by the thumb.
            ForEach([[LogiCore.Button.ratchet, .middle], [.thumb, .back, .forward]]
                .map { $0.filter(page.mouse.buttons.contains) }.filter { !$0.isEmpty }, id: \.self) { group in
                Card(rows: group.map(row))
            }
            Spacer(minLength: 0)
            Text(page.note)  // sits at the bottom of the page
                .font(.callout)
                .foregroundColor(.secondary)
                .padding(.leading, 12)
        }
    }
}

/// A tab pill in the popover's page switcher.
struct PageTab: View {
    let name: String
    let picked: Bool
    let pick: () -> Void

    private var icon: String {
        name == PanelModel.generalPage ? "gearshape.fill" : "computermouse.fill"
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 11.5, weight: .medium))
            Text(name)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
        }
        .foregroundColor(picked ? .white : .primary)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(picked ? Color(nsColor: .selectedContentBackgroundColor)
                         : Color.primary.opacity(0.06)))
        .contentShape(Rectangle())
        .onTapGesture(perform: pick)
    }
}

struct PanelView: View {
    static let width: CGFloat = 460
    static let height: CGFloat = 600

    @ObservedObject var model: PanelModel
    var quit: () -> Void = { NSApp.terminate(nil) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header: app name, live status, and master on/off switch.
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("logi scroll")
                        .font(.system(size: 14, weight: .semibold))
                    Text(model.summary)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Toggle("", isOn: Binding(get: { model.isOn }, set: { model.setOn($0) }))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 10)

            // Page switcher: General, then each connected mouse in name order.
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    PageTab(name: PanelModel.generalPage, picked: model.picked == PanelModel.generalPage) {
                        model.picked = PanelModel.generalPage
                    }
                    ForEach(model.mice) { page in
                        PageTab(name: page.id, picked: model.picked == page.id) {
                            model.picked = page.id
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
            }

            Divider()

            // Settings page: scrolls when taller than the popover.
            ScrollView(.vertical) {
                Group {
                    if let page = model.mice.first(where: { $0.id == model.picked }) {
                        MouseView(page: page)
                    } else {
                        GeneralView(model: model)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .frame(maxHeight: .infinity, alignment: .top)

            Divider()

            // Footer: Quit.
            HStack {
                Spacer()
                SwiftUI.Button(action: quit) {
                    HStack(spacing: 6) {
                        Text("Quit")
                        Text("\u{2318}Q")
                            .foregroundColor(.secondary)
                    }
                    .font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .keyboardShortcut("q", modifiers: .command)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
        }
        .frame(width: PanelView.width, height: PanelView.height)
    }
}
