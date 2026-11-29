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

    /// Show or clear the "Saving..." note.
    func poll() {
        let text = mouse.saving || monotonic() < shownUntil ? "Saving\u{2026}" : ""
        if note != text { note = text }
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
    @Published var onTop: Bool
    @Published var stats = ""
    @Published var mice: [MousePage] = []  // in name order
    @Published var picked = PanelModel.generalPage
    weak var window: NSWindow?
    private var last: General  // the values last shown; what differs later gets saved
    private var version = -1   // the list of mice the window shows
    private var timer: Timer?

    init(settings: LogiCore.Settings) {
        self.settings = settings
        let general = settings.general
        ratio = general.ratio
        smooth = general.smooth
        floor = general.floor
        trail = general.trail != 0 ? general.trail : trailRange.upperBound + 1
        invert = general.invert
        onTop = general.onTop
        last = general
    }

    /// Keep up with the controller, while the window is open.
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

    /// What the General page says, as settings.
    var general: General {
        var g = General()
        g.ratio = ((ratio / 0.05).rounded() * 0.05 * 100).rounded() / 100
        g.smooth = smooth.rounded()
        let trail = (self.trail * 2).rounded() / 2  // steps of half a millimetre
        g.trail = trail <= trailRange.upperBound ? trail : 0  // the last step: no limit
        g.floor = floor.rounded()
        g.invert = invert
        g.onTop = onTop
        return g
    }

    var ratioText: String { String(format: "\u{00d7}%.2f", general.ratio) }
    var smoothText: String { general.smooth != 0 ? String(format: "%.0f ms", general.smooth) : "off" }
    var trailText: String { general.trail != 0 ? String(format: "%g mm", general.trail) : "no limit" }
    var floorText: String { general.floor != 0 ? String(format: "%.0f ms", general.floor) : "none" }

    /// Pass what the General page says on to the settings; returns it.
    @discardableResult
    private func apply() -> General {
        let g = general
        settings.general = g
        window?.level = g.onTop ? .floating : .normal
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
        }
        for page in mice {
            page.poll()
        }
        let f = settings.figures
        let text = "\(settings.active ?? "no mouse has scrolled yet")\n"
            + String(format: "wheel speed    %5.1f rot/s\n", f.speed)
            + String(format: "smoothing      %5.0f ms now\n", settings.smoothNow * 1000)
            + String(format: "page trails by %5.1f mm\n", settings.trailing)
            + String(format: "last movement  %5.1f rot/s peak\n", f.peak)
            + String(format: "               %5.2f rotations in %.1f s", f.rotations, f.seconds)
        if stats != text { stats = text }
    }
}

// ---------------------------------------------------------------- views

/// One row of a page: a name, a slider, and what the slider is at.
struct SliderRow: View {
    let name: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let text: String
    let changed: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text(name).frame(width: 118, alignment: .leading)
            Slider(value: Binding(get: { value }, set: { value = $0; changed() }), in: range)
                .frame(width: 210)
            Text(text).frame(width: 72, alignment: .leading)
        }
    }
}

struct GeneralView: View {
    @ObservedObject var model: PanelModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SliderRow(name: "Ratio", value: $model.ratio, range: ratioRange,
                      text: model.ratioText, changed: model.changed)
            SliderRow(name: "Smoothing", value: $model.smooth, range: smoothRange,
                      text: model.smoothText, changed: model.changed)
            SliderRow(name: "Smoothing floor", value: $model.floor, range: floorRange,
                      text: model.floorText, changed: model.changed)
            SliderRow(name: "Trail", value: $model.trail,
                      range: trailRange.lowerBound...(trailRange.upperBound + 1),
                      text: model.trailText, changed: model.changed)
            Toggle("Invert direction",
                   isOn: Binding(get: { model.invert }, set: { model.invert = $0; model.changed() }))
                .padding(.top, 8)
            Toggle("Keep this window on top",
                   isOn: Binding(get: { model.onTop }, set: { model.onTop = $0; model.changed() }))
            Text(model.stats)
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(.secondary)
                .padding(.top, 12)
        }
    }
}

/// A mouse's page, with what that mouse has: the force, the wheel's resolution, the
/// pointer's DPI.
struct MouseView: View {
    @ObservedObject var page: MousePage

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SliderRow(name: "Force", value: $page.force, range: 0...100,
                      text: page.forceText, changed: page.forceChanged)
            HStack(spacing: 10) {
                Text("Scroll resolution").frame(width: 118, alignment: .leading)
                Picker("", selection: Binding(get: { page.hires },
                                              set: { page.hires = $0; page.hiresChanged() })) {
                    Text("Low").tag(false)
                    Text("High").tag(true)
                }
                .pickerStyle(.radioGroup)
                .horizontalRadioGroupLayout()
                .labelsHidden()
            }
            if !page.mouse.dpis.isEmpty {
                SliderRow(name: "DPI", value: $page.dpiAt,
                          range: 0...Double(max(page.mouse.dpis.count - 1, 1)),
                          text: String(page.dpiValue), changed: page.dpiChanged)
            }
            if page.mouse.hasSideWheel {
                HStack(spacing: 10) {
                    Text("Side wheel").frame(width: 118, alignment: .leading)
                    Picker("", selection: Binding(get: { page.side },
                                                  set: { page.side = $0; page.sideChanged() })) {
                        ForEach(SideMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 140, alignment: .leading)
                }
            }
            Spacer(minLength: 12)
            Text(page.note).foregroundColor(.secondary)  // sits at the bottom of the page
        }
    }
}

/// An entry in the list down the left.
struct PageItem: View {
    let name: String
    let picked: Bool
    let pick: () -> Void

    var body: some View {
        HStack(spacing: 9) {
            PageIcon(page: name)
                .frame(width: 22, height: 22)
            Text(name)
            Spacer(minLength: 0)
        }
        .foregroundColor(picked ? .white : .primary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(minWidth: 170, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6)
            .fill(picked ? Color(nsColor: .selectedContentBackgroundColor) : .clear))
        .contentShape(Rectangle())
        .onTapGesture(perform: pick)
    }
}

struct PanelView: View {
    @ObservedObject var model: PanelModel

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            // General, a gap, then the mice in name order.
            VStack(alignment: .leading, spacing: 2) {
                PageItem(name: PanelModel.generalPage, picked: model.picked == PanelModel.generalPage) {
                    model.picked = PanelModel.generalPage
                }
                .padding(.bottom, 12)
                ForEach(model.mice) { page in
                    PageItem(name: page.id, picked: model.picked == page.id) {
                        model.picked = page.id
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 12)
            .fixedSize()
            .frame(maxHeight: .infinity, alignment: .top)
            Divider()
            // Every page is as big as the General one, so the window keeps its size.
            ZStack(alignment: .topLeading) {
                GeneralView(model: model)
                    .opacity(model.picked == PanelModel.generalPage ? 1 : 0)
                    .allowsHitTesting(model.picked == PanelModel.generalPage)
                if let page = model.mice.first(where: { $0.id == model.picked }) {
                    MouseView(page: page)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .fixedSize()
        }
        .fixedSize()
    }
}
