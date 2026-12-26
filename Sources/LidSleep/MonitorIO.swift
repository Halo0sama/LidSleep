import Foundation

/// 监控循环的系统边界，测试时可注入虚拟时钟和无副作用的电源操作。
@MainActor
struct MonitorIO {
    var defaults = UserDefaults.standard
    var now: () -> ContinuousClock.Instant = { .now }
    var uptime: () -> SuspendingClock.Instant = { .now }
    var wakeState: () -> SystemWake = SystemWake.read
    var closed: () -> Bool? = LidReader.readLidClosed
    var powered: () -> Bool? = DockState.isACPowered
    var external: () -> Bool? = DockState.hasExternalDisplay
    var holders: () -> [SleepAssertions.Holder]? = SleepAssertions.currentHolders
    var arm: (Recovery) -> Bool = { $0.arm() }
    var takeover: (Bool) -> Bool = ClamshellControl.setLidSleepDisabled
    var hold: (CountdownLock, ContinuousClock.Instant) -> Bool = { $0.hold(until: $1) }
    var display: @MainActor (LidDisplayController.Command) async -> Bool = DisplayPower.perform
    var notify: (String, String) -> Void = SleepNotifier.notify
    var submit: @MainActor (@MainActor () -> Bool) async -> Bool? = SleepController.sleepNow
}
