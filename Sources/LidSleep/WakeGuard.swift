import Foundation
import IOKit
import IOKit.pwr_mgt

/// XNU 在根电源域发布当前系统能力。显示器熄屏并不意味着失去图形能力。
enum SystemWake: String {
    case full, dark, transition, unknown

    init(capabilities: UInt64?) {
        guard let bits = capabilities else { self = .unknown; return }
        guard bits & UInt64(kIOPMSystemCapabilityCPU) != 0 else { self = .transition; return }
        self = bits & UInt64(kIOPMSystemCapabilityGraphics) == 0 ? .dark : .full
    }

    static func read() -> Self {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return .unknown }
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(
            service, "System Capabilities" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? NSNumber
        return Self(capabilities: value?.uint64Value)
    }
}

/// DarkWake 期间计时器仍可能执行，但不应重启合盖周期，也不应累计失败次数。
struct WakeGuard {
    struct Sample {
        let continuous: ContinuousClock.Instant
        let uptime: SuspendingClock.Instant

        func crossedSleep(since earlier: Sample) -> Bool {
            // 只有连续时钟跨过了系统睡眠。主线程繁忙时两个时钟都前进。
            (continuous - earlier.continuous) - (uptime - earlier.uptime) > .seconds(1)
        }
    }

    enum Action: Equatable {
        case proceed, pause, enteredMaintenance, resumed, cancelled
    }

    private var previous: Sample?
    private var preparing: SuspendingClock.Instant?
    private var maintenance = false
    var paused: Bool { preparing != nil || maintenance }

    mutating func willSleep(at sample: Sample) {
        previous = sample
        if !maintenance && preparing == nil { preparing = sample.uptime }
    }

    mutating func evaluate(_ state: SystemWake, at sample: Sample, lidClosed: Bool?) -> Action {
        let slept = previous.map { sample.crossedSleep(since: $0) } ?? false
        previous = sample

        // 即使未收到 willSleep，或刚唤醒时能力值还没更新，也要先作废旧请求。
        if state == .dark || state == .transition || slept {
            preparing = nil
            if maintenance { return .pause }
            maintenance = true
            return .enteredMaintenance
        }
        if maintenance {
            // 已确认睡过后，读取失败不能当成完整唤醒。开盖或 didWake 可兜底。
            guard state == .full || lidClosed == false else { return .pause }
            maintenance = false
            return .resumed
        }
        if let preparing {
            guard sample.uptime >= preparing + .seconds(30) else { return .pause }
            self.preparing = nil
            return .cancelled
        }
        return .proceed
    }
}
