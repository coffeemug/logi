// The display that comes up when a button changes what the side wheel does: the
// modes in a row, the one now in use picked out. After the system's own for the
// volume and the brightness.

import AppKit
import LogiCore
import SwiftUI

extension SideMode {
    /// The system symbol that stands for it.
    var symbol: String {
        switch self {
        case .scroll: return "arrow.left.and.right"
        case .volume: return "speaker.wave.2.fill"
        case .brightness: return "sun.max.fill"
        }
    }
}

struct SideOverlayView: View {
    let mode: SideMode

    var body: some View {
        HStack(spacing: 6) {
            ForEach(SideMode.allCases) { each in
                VStack(spacing: 4) {
                    Image(systemName: each.symbol)
                        .font(.system(size: 17, weight: .semibold))
                        .frame(height: 20)
                    Text(each.title)
                        .font(.system(size: 10, weight: .medium))
                }
                .foregroundColor(.white.opacity(each == mode ? 1 : 0.45))
                .frame(width: 78, height: 48)
                .background(Capsule(style: .continuous)
                    .fill(Color.white.opacity(each == mode ? 0.18 : 0)))
            }
        }
        .padding(6)
        .background(SideOverlayGround().clipShape(Capsule(style: .continuous)))
        .overlay(Capsule(style: .continuous).strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
        .environment(\.colorScheme, .dark)
    }
}

/// The dark, translucent ground the system's own displays have.
struct SideOverlayGround: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.appearance = NSAppearance(named: .vibrantDark)
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

/// Shows it, at the top right of the screen the pointer is on, for a moment.
final class SideOverlay: @unchecked Sendable {  // used on the main thread only
    static let stays = 1.2   // how long it stays up after the last change (seconds)
    static let fades = 0.25  // and how long it takes to go

    private var panel: NSPanel?
    private var hide: DispatchWorkItem?

    func show(_ mode: SideMode) {
        let host = NSHostingView(rootView: SideOverlayView(mode: mode))
        let size = host.fittingSize
        let panel = self.panel ?? {
            let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.level = .statusBar
            panel.ignoresMouseEvents = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            panel.isReleasedWhenClosed = false
            return panel
        }()
        self.panel = panel
        panel.contentView = host
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main
        if let area = screen?.visibleFrame {
            panel.setFrame(NSRect(x: area.maxX - size.width - 12, y: area.maxY - size.height - 12,
                                  width: size.width, height: size.height), display: true)
        }
        hide?.cancel()
        panel.animator().alphaValue = 1
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        let hide = DispatchWorkItem { [weak self] in
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = SideOverlay.fades
                panel.animator().alphaValue = 0
            }, completionHandler: {
                if self?.hide?.isCancelled == false { panel.orderOut(nil) }
            })
        }
        self.hide = hide
        DispatchQueue.main.asyncAfter(deadline: .now() + SideOverlay.stays, execute: hide)
    }
}
