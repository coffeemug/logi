// The permission the app needs from macOS, and the window that asks for it when it
// starts without it.

import AppKit
import IOKit.hid
import SwiftUI

/// The state of the permission, kept up to date while the window is open.
///
/// The app posts scroll events and reads the mice's wheels. The first needs
/// Accessibility. The second would need Input Monitoring, but an app that has
/// Accessibility is given that without being listed for it: see listen().
final class Permissions: ObservableObject {
    /// To post scroll events.
    ///
    /// Asked of the Accessibility API, which knows at once when the permission is
    /// given. CGPreflightPostEventAccess goes on saying no until the app is restarted.
    static var accessibility: Bool { AXIsProcessTrusted() || CGPreflightPostEventAccess() }

    /// Ask to read input devices. With Accessibility in place the system says yes
    /// without asking the user.
    static func listen() {
        _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
    }

    @Published var accessibility = Permissions.accessibility
    var granted: (() -> Void)?  // called once it is in place
    private var timer: Timer?

    /// Watch for the permission being given.
    func watch() {
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.check() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func check() {
        if accessibility != Permissions.accessibility { accessibility.toggle() }
        if accessibility {
            timer?.invalidate()
            timer = nil
            granted?()
        }
    }

    /// Remove the app's entries for the permission from the system's lists.
    ///
    /// The system only asks an app for a permission once: after that a request does
    /// nothing, whether the answer was no or the entry is a stale one from an
    /// earlier build of the app. With its entry gone the app is new to the system
    /// again, and the prompt comes up.
    func forget() {
        guard let app = Bundle.main.bundleIdentifier else { return }
        for service in ["Accessibility", "PostEvent", "ListenEvent"] {
            let reset = Process()
            reset.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            reset.arguments = ["reset", service, app]
            reset.standardOutput = FileHandle.nullDevice
            reset.standardError = FileHandle.nullDevice
            if (try? reset.run()) != nil {
                reset.waitUntilExit()
            }
        }
    }

    /// Have the system ask. The app's entry is removed again first, so that the
    /// prompt also comes up on a second try after a no.
    func allow() {
        forget()
        // Asked through the Accessibility API, the same one that is watched for the
        // answer. (CGRequestPostEventAccess asks for a narrower permission, and only
        // once in the life of the process.)
        let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        _ = AXIsProcessTrustedWithOptions(prompt as CFDictionary)
    }
}

struct PermissionsView: View {
    @ObservedObject var permissions: Permissions

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: permissions.accessibility ? "checkmark.circle.fill"
                                                            : "hand.raised.circle")
                    .font(.system(size: 30))
                    .foregroundColor(permissions.accessibility ? .green : .primary)
                VStack(alignment: .leading, spacing: 4) {
                    Text("logi scroll needs the Accessibility permission").font(.headline)
                    Text("It scrolls the page for the mouse's wheel, and macOS only lets an "
                         + "app do that with this permission. Switch logi scroll on in the "
                         + "Accessibility list in System Settings; it starts by itself once "
                         + "that is done.")
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
                Button("Allow\u{2026}", action: permissions.allow)
                    .keyboardShortcut(.defaultAction)
                    .disabled(permissions.accessibility)
            }
        }
        .padding(22)
        .frame(width: 460)
    }
}
