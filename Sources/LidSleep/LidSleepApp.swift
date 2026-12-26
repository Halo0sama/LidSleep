import SwiftUI

@main
struct LidSleepApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        if CommandLine.arguments.contains("--recover-on-eof") { Recovery.watch(); exit(0) }
        // CLI 探测模式：LidSleep --probe（不启动 GUI，探测后退出）
        if CommandLine.arguments.contains("--probe") {
            LidProbe.run()
            exit(0)
        }
    }

    var body: some Scene {
        MenuBarExtra {
            ControlPanelView()
        } label: {
            Image(systemName: AppState.shared.monitor.menuIcon)
                .accessibilityLabel("LidSleep")
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        SleepNotifier.activate()
        AppState.shared.monitor.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        // 退出前务必恢复原生合盖睡眠，避免接管状态残留
        AppState.shared.monitor.shutdown()
    }
}
