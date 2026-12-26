import AppKit
import IOKit.ps

@MainActor
final class PowerEvents {
    enum Event: Sendable { case sleep, wake, changed }
    private var tokens: [(NotificationCenter, NSObjectProtocol)] = []
    private var power: CFRunLoopSource?
    private let callback: @MainActor (Event) -> Void

    init(_ callback: @escaping @MainActor (Event) -> Void) {
        self.callback = callback
        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.willSleepNotification, .sleep)
        observe(workspace, NSWorkspace.didWakeNotification, .wake)
        observe(.default, NSApplication.didChangeScreenParametersNotification, .changed)
        power = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            MainActor.assumeIsolated {
                Unmanaged<PowerEvents>.fromOpaque(context).takeUnretainedValue().callback(.changed)
            }
        }, Unmanaged.passUnretained(self).toOpaque())?.takeRetainedValue()
        if let power { CFRunLoopAddSource(CFRunLoopGetMain(), power, .commonModes) }
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, _ event: Event) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.callback(event) }
        }
        tokens.append((center, token))
    }

    func stop() {
        if let power { CFRunLoopSourceInvalidate(power) }
        for (center, token) in tokens { center.removeObserver(token) }
        tokens.removeAll()
    }
}
