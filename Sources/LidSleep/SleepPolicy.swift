import Foundation
import IOKit.pwr_mgt

enum SleepPolicy: String {
    case smart, tasks
}

enum AppRule: String, CaseIterable {
    case automatic = "按策略"
    case wait = "始终等待"
    case ignore = "忽略"
}

enum RequestEffect: Equatable {
    case wait, temporary, ignored, media, tasksOnly, graceEnded

    var delaysSleep: Bool { self == .wait || self == .temporary }
}

struct SleepFilter: Equatable {
    private var transientSince: ContinuousClock.Instant?
    private var countdownStarted = false

    mutating func beganCountdown() { countdownStarted = true }

    // 只在实际决策时启动宽限计时。面板可以无副作用地查询同一条规则。
    func effect(of item: SleepAssertions.Holder, mode: SleepPolicy, rule: AppRule,
                now: ContinuousClock.Instant) -> RequestEffect {
        switch rule {
        case .ignore: return .ignored
        case .wait: return .wait
        case .automatic: break
        }
        if item.agent || item.processName == "caffeinate" { return .wait }
        if mode == .tasks { return .tasksOnly }
        if item.mediaRemoteTap { return .media }
        guard item.transient else { return .wait }
        if countdownStarted || transientSince.map({ now >= $0 + .seconds(30) }) == true {
            return .graceEnded
        }
        return .temporary
    }

    mutating func blockers(_ holders: [SleepAssertions.Holder], mode: SleepPolicy,
                           rules: [String: AppRule], now: ContinuousClock.Instant) -> [SleepAssertions.Holder] {
        holders.filter { item in
            let result = effect(of: item, mode: mode, rule: rules[item.processName] ?? .automatic, now: now)
            if result == .temporary && transientSince == nil { transientSince = now }
            return result.delaysSleep
        }
    }
}

struct SleepRetry {
    private(set) var attempts = 0
    private(set) var deadline: ContinuousClock.Instant?
    var exhausted: Bool { attempts >= 3 }
    mutating func failed(at now: ContinuousClock.Instant) {
        attempts += 1
        deadline = exhausted ? nil : now + .seconds(attempts == 1 ? 5 : 15)
    }
}

/// 为倒计时单独保活。若进程卡住，IOKit 超时后自行释放。
final class CountdownLock {
    private var id: IOPMAssertionID?
    private var end: ContinuousClock.Instant?
    func release() {
        if let id { IOPMAssertionRelease(id) }
        id = nil
        end = nil
    }
    func hold(until instant: ContinuousClock.Instant) -> Bool {
        if end == instant { return true }
        release()
        var token: IOPMAssertionID = 0
        let seconds = max(1, Double((instant - .now).components.seconds))
        let result = IOPMAssertionCreateWithDescription(
            kIOPMAssertPreventUserIdleSystemSleep as CFString,
            SleepAssertions.countdownName as CFString, nil, nil, nil,
            seconds + 5, kIOPMAssertionTimeoutActionRelease as CFString, &token)
        guard result == kIOReturnSuccess else { return false }
        id = token
        end = instant
        return true
    }
}
