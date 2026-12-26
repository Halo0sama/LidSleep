import Foundation
import IOKit
import IOKit.pwr_mgt
import os

/// 盖子状态读取。
/// macOS 27 实测：盖子状态位于 IOPMrootDomain 的 "AppleClamshellState"（true=合上）。
/// 旧系统回退 AppleSmartBattery 的 "Clamshell"。
enum LidReader {
    /// true=合上、false=打开、nil=无法读取
    static func readLidClosed() -> Bool? {
        readRootDomain() ?? readSmartBattery()
    }

    private static func readRootDomain() -> Bool? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let raw = IORegistryEntryCreateCFProperty(service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0) else {
            return nil
        }
        guard let number = raw.takeRetainedValue() as? NSNumber else { return nil }
        return number.boolValue
    }

    private static func readSmartBattery() -> Bool? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let raw = IORegistryEntryCreateCFProperty(service, "Clamshell" as CFString, kCFAllocatorDefault, 0) else {
            return nil
        }
        guard let number = raw.takeRetainedValue() as? NSNumber else { return nil }
        return number.boolValue
    }
}

/// 仅在盖子可读且未连接外屏供电时接管合盖策略。
@MainActor
@Observable
final class LidMonitor {
    private(set) var lidClosed: Bool?
    private(set) var isDocked: Bool?
    private(set) var takeoverActive = false
    private(set) var waitingHolders: [SleepAssertions.Holder] = []
    private(set) var allHolders: [SleepAssertions.Holder] = []
    private(set) var powerSettings = SystemPowerSettings.unavailable
    private(set) var isRequestingSleep = false
    private(set) var lastAction: String?

    var policy: SleepPolicy {
        didSet { io.defaults.set(policy.rawValue, forKey: "lidSleepPolicy") }
    }
    private(set) var rules: [String: AppRule]

    func setRule(_ rule: AppRule, for name: String) {
        rules[name] = rule == .automatic ? nil : rule
        // 保持原有偏好键，方便从旧版升级或退回。
        io.defaults.set(rules.filter { $0.value == .wait }.keys.sorted(), forKey: "lidSleepTrusted")
        io.defaults.set(rules.filter { $0.value == .ignore }.keys.sorted(), forKey: "lidSleepIgnoredApps")
    }

    /// -1 跟随系统显示器关闭时间，0 表示立即。
    var delayMode: Int {
        didSet {
            io.defaults.set(delayMode, forKey: "lidSleepReleaseDelay")
            if delayMode == -1 { refreshPowerSettings() }
        }
    }

    var keepAwakeMode: KeepAwakeMode {
        didSet {
            guard keepAwakeMode != oldValue else { return }
            io.defaults.set(keepAwakeMode.rawValue, forKey: "lidSleepKeepAwakeMode")
            keepAwakeRetryAt = nil
            nextDockCheck = nil
            if pollTimer != nil { poll() }
        }
    }

    var enabled: Bool {
        didSet {
            guard enabled != oldValue else { return }
            io.defaults.set(enabled, forKey: Self.enabledKey)
            guard pollTimer != nil else { return }
            retry = SleepRetry()
            if enabled {
                poll(forceTakeoverUpdate: true)
            } else {
                resetCycle()
                lidDisplay.update(lidClosed: nil)
                lidClosed = nil
                isDocked = nil
                allHolders = []
                lastAssertionRead = nil
                updateTakeover(target: false, at: .now, force: true)
            }
        }
    }

    var isKeepingAwake: Bool { keepAwakeAssertion != nil }

    var menuIcon: String {
        if isKeepingAwake { return "cup.and.saucer.fill" }
        return enabled ? "moon.zzz.fill" : "moon.zzz"
    }

    var lastError: String? { takeoverError ?? keepAwakeError ?? sleepError }

    var appRows: [AppImpact] {
        let context: AppImpact.Context
        if !assertionsAvailable { context = .unknown }
        else if !enabled || isDocked == true || retry.exhausted { context = .system }
        else if lidClosed == nil || isDocked == nil || !takeoverActive || takeoverError != nil { context = .unknown }
        else if keepAwakeRequested { context = .keepAwake }
        else if isRequestingSleep { context = .requesting }
        else { context = .active }

        let current = lidClosed == true ? filter : SleepFilter()
        let now = io.now()
        let groups = Dictionary(grouping: allHolders, by: \.processName)
        return Set(groups.keys).union(rules.keys).map { name in
            let rule = rules[name] ?? .automatic
            let effects = (groups[name] ?? []).map {
                current.effect(of: $0, mode: policy, rule: rule, now: now)
            }
            return AppImpact(name: name, rule: rule, effects: effects, context: context)
        }.sorted {
            if $0.priority != $1.priority { return $0.priority < $1.priority }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    var willWait: Bool { appRows.contains { $0.delaysSleep } }

    var ruleHint: String {
        let active = appRows.filter(\.delaysSleep)
        if lidClosed == false, let only = active.first {
            if active.count == 1 {
                return "按当前状态，忽略 \(only.name) 后合盖会立即睡眠，可能中断任务。"
            }
            return "目前会等 \(active.count) 个应用。忽略其中一个，仍会等其他应用，已忽略的任务可能中断。"
        }
        return "规则只在应用请求防休眠时生效。选「按策略」可清除单独设置。"
    }

    var statusLine: String {
        if isRequestingSleep { return "正在请求系统睡眠" }
        if retry.exhausted { return "本次合盖由系统管理" }
        if !enabled { return takeoverActive ? "正在恢复系统合盖策略" : "合盖后由系统管理" }
        guard let lidClosed else { return "无法读取盖子状态" }
        guard let isDocked else { return "无法确认外屏和电源状态" }
        if isDocked { return "外接屏供电中 · 合盖由系统管理" }
        if takeoverError != nil { return "合盖接管异常" }
        guard takeoverActive else { return "正在确认合盖策略" }
        if keepAwakeRequested { return lidClosed ? "正在保持唤醒" : "合盖后保持唤醒" }
        guard assertionsAvailable else { return "正在确认合盖后能否睡眠" }
        if !lidClosed { return willWait ? "合盖后继续运行" : "合盖后立即睡眠" }
        if !waitingHolders.isEmpty { return "等待任务结束" }
        if isCountingDown { return "任务已结束 · 等待自动睡眠" }
        if retry.attempts > 0 { return "等待重试睡眠" }
        return "正在确认系统睡眠"
    }

    var statusDetail: String? {
        guard lidClosed == false else { return nil }
        let rows = appRows.filter(\.delaysSleep)
        guard !rows.isEmpty else { return nil }
        let after = releaseDelayMinutes == 0 ? "立即睡眠" : "延迟 \(releaseDelayMinutes) 分钟睡眠"
        if rows.allSatisfy(\.temporaryOnly) {
            return "临时系统活动最多等 30 秒，随后\(after)"
        } else if rows.count == 1 {
            return "\(rows[0].name) 的防休眠请求结束后，\(after)"
        }
        return "需等待 \(rows.count) 个应用，所有等待结束后\(after)"
    }

    var releaseDelayMinutes: Int {
        if delayMode >= 0 { return delayMode }
        if let minutes = powerSettings.displaySleepMinutes, minutes > 0 { return minutes }
        return 30
    }

    private(set) var assertionsAvailable = false
    private(set) var isCountingDown = false
    private var keepAwakeRequested = false
    @ObservationIgnored var panelVisible = false
    private var takeoverError: String?
    private var keepAwakeError: String?
    private var keepAwakeAssertion: IOPMAssertionID?
    private var sleepError: String?

    @ObservationIgnored private let io: MonitorIO
    @ObservationIgnored private var nextDockCheck: ContinuousClock.Instant?
    @ObservationIgnored private var cachedAC: Bool?
    @ObservationIgnored private var cachedExternal: Bool?
    @ObservationIgnored private let recovery = Recovery()
    @ObservationIgnored private let countdown = CountdownLock()
    @ObservationIgnored private var events: PowerEvents?
    private var filter = SleepFilter()
    private var retry = SleepRetry()
    @ObservationIgnored private var confirmation: SuspendingClock.Instant?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var wakeGuard = WakeGuard()
    @ObservationIgnored private var pendingAutomaticSleep = false
    private var wakeSample: WakeGuard.Sample { .init(continuous: io.now(), uptime: io.uptime()) }
    @ObservationIgnored private var lastDecision: String?
    @ObservationIgnored private var pollTimer: Timer?
    @ObservationIgnored private var cycle = LidSleepCycle()
    @ObservationIgnored private let lidDisplay: LidDisplayController
    @ObservationIgnored private var lastAssertionRead: ContinuousClock.Instant?
    @ObservationIgnored private var lastTakeoverAttempt: ContinuousClock.Instant?
    @ObservationIgnored private var lastTakeoverTarget: Bool?
    @ObservationIgnored private var keepAwakeRetryAt: ContinuousClock.Instant?
    @ObservationIgnored private var lastPowerSettingsRead: ContinuousClock.Instant?
    @ObservationIgnored private var readingPowerSettings = false
    @ObservationIgnored private var automaticSleepMayContinue = false

    private static let logger = Logger(subsystem: "com.halo.lidsleep", category: "monitor")
    private static let enabledKey = "lidSleepEnabled"
    private static let assertionInterval = Duration.seconds(2)
    private static let takeoverInterval = Duration.seconds(10)
    private static let keepAwakeRetryInterval = Duration.seconds(2)
    private static let powerSettingsInterval = Duration.seconds(30)

    init(io: MonitorIO = MonitorIO()) {
        self.io = io
        self.lidDisplay = LidDisplayController(perform: io.display)
        let defaults = io.defaults
        keepAwakeMode = defaults.string(forKey: "lidSleepKeepAwakeMode")
            .flatMap(KeepAwakeMode.init(rawValue:)) ?? .off
        delayMode = defaults.object(forKey: "lidSleepReleaseDelay") as? Int ?? -1
        // 旧版本允许同时标星和忽略，冲突时沿用原先的忽略优先级。
        var saved: [String: AppRule] = [:]
        for name in defaults.stringArray(forKey: "lidSleepTrusted") ?? [] { saved[name] = .wait }
        for name in defaults.stringArray(forKey: "lidSleepIgnoredApps") ?? [] { saved[name] = .ignore }
        rules = saved
        policy = SleepPolicy(rawValue: defaults.string(forKey: "lidSleepPolicy") ?? "") ?? .smart
        enabled = defaults.object(forKey: Self.enabledKey) == nil || defaults.bool(forKey: Self.enabledKey)
    }

    func start(interval: TimeInterval = 0.5) {
        guard pollTimer == nil else { return }
        guard recovery.acquire() else {
            takeoverError = "无法独占合盖控制，请检查是否已有实例运行。"
            return
        }
        takeoverActive = recovery.pending
        events = PowerEvents { [weak self] event in self?.powerChanged(event) }
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        timer.tolerance = interval / 5
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
        poll()
    }

    func shutdown() {
        events?.stop()
        events = nil
        pollTimer?.invalidate()
        pollTimer = nil
        resetCycle()
        lidDisplay.update(lidClosed: nil)
        keepAwakeRetryAt = nil
        updateKeepAwake(target: false, at: .now)
        updateTakeover(target: false, at: .now, force: true)
        recovery.finish()
    }

    func powerChanged(_ event: PowerEvents.Event) {
        switch event {
        case .sleep:
            if !wakeGuard.paused { pendingAutomaticSleep = cycle.phase == .requested }
            wakeGuard.willSleep(at: wakeSample)
            suspendCycle()
            lastAction = "收到系统即将睡眠通知"
            Self.logger.notice("系统即将睡眠")
            return
        case .wake:
            // 通知和硬件状态可能不同步。明确的后台状态优先于唤醒通知。
            let state = io.wakeState()
            if state == .dark || state == .transition {
                _ = permitsSleepWork(lidClosed: lidClosed, state: state)
                return
            }
            wakeGuard = WakeGuard()
            resumeMonitoring()
        case .changed: break
        }
        guard pollTimer != nil else { return }
        lastPowerSettingsRead = nil
        lastAssertionRead = nil
        poll(forceTakeoverUpdate: true)
    }

    private func suspendCycle() {
        resetCycle()
        lidDisplay.update(lidClosed: nil)
    }

    private func resumeMonitoring() {
        pendingAutomaticSleep = false
        retry = SleepRetry()
        sleepError = nil
        resetCycle()
        lastPowerSettingsRead = nil
        lastAssertionRead = nil
        nextDockCheck = nil
        lastTakeoverAttempt = nil
        lastAction = "系统已唤醒"
        Self.logger.notice("系统已唤醒，重新判断合盖状态")
    }

    /// 轮询、异步返回和 pmset 兜底都可能恰好在一次后台唤醒时执行。
    private func permitsSleepWork(lidClosed: Bool?, state: SystemWake) -> Bool {
        switch wakeGuard.evaluate(state, at: wakeSample, lidClosed: lidClosed) {
        case .pause: return false
        case .enteredMaintenance:
            pendingAutomaticSleep = false
            suspendCycle()
            retry = SleepRetry()
            sleepError = nil
            Self.logger.notice("暂停合盖决策，已跨过睡眠或进入后台唤醒：\(state.rawValue, privacy: .public)")
            return false
        case .resumed:
            resumeMonitoring()
        case .cancelled:
            Self.logger.notice("睡眠通知后持续清醒 30 秒，重新核验")
            if enabled && lidClosed == true {
                if pendingAutomaticSleep {
                    cycle.markRequested()
                    confirmation = io.uptime()
                } else {
                    cycle.enter(.lidClosed)
                }
            }
            pendingAutomaticSleep = false
        case .proceed: break
        }
        return true
    }

    func refreshPowerSettings() {
        guard !readingPowerSettings else { return }
        readingPowerSettings = true
        Task { [weak self] in
            let values = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: SystemPowerSettings.read())
                }
            }
            guard let self else { return }
            self.powerSettings = values
            self.lastPowerSettingsRead = .now
            self.readingPowerSettings = false
        }
    }

    func sleepManually() {
        requestSleep(label: "手动睡眠")
    }

    private func updateKeepAwake(target: Bool, at now: ContinuousClock.Instant) {
        guard target != isKeepingAwake else {
            keepAwakeError = nil
            keepAwakeRetryAt = nil
            return
        }
        if let keepAwakeRetryAt, now < keepAwakeRetryAt { return }

        let result: IOReturn
        if let assertionID = keepAwakeAssertion {
            result = IOPMAssertionRelease(assertionID)
            if result == kIOReturnSuccess || result == kIOReturnNotFound { keepAwakeAssertion = nil }
        } else {
            var assertionID: IOPMAssertionID = 0
            result = IOPMAssertionCreateWithName(
                kIOPMAssertPreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                SleepAssertions.keepAwakeName as CFString,
                &assertionID
            )
            if result == kIOReturnSuccess { keepAwakeAssertion = assertionID }
        }

        if target == isKeepingAwake {
            keepAwakeError = nil
            keepAwakeRetryAt = nil
            Self.logger.notice("保持唤醒状态更新：\(target, privacy: .public)")
        } else {
            if keepAwakeError == nil { Self.logger.error("保持唤醒更新失败：\(result, privacy: .public)") }
            keepAwakeError = target ? "无法开启保持唤醒，正在重试。" : "无法解除保持唤醒，正在重试。"
            keepAwakeRetryAt = now + Self.keepAwakeRetryInterval
        }
    }

    /// 接管时定期重申策略，恢复失败时重试。
    private func updateTakeover(target: Bool, at now: ContinuousClock.Instant, force: Bool = false) {
        if !target && !takeoverActive {
            takeoverError = nil
            lastTakeoverTarget = nil
            return
        }
        if !force, lastTakeoverTarget == target,
           let lastTakeoverAttempt, now < lastTakeoverAttempt + (takeoverError == nil ? Self.takeoverInterval : .seconds(2)) { return }

        lastTakeoverAttempt = now
        lastTakeoverTarget = target
        if target && !io.arm(recovery) {
            takeoverError = "恢复保护不可用，正在交还系统策略。"
            if takeoverActive && io.takeover(false) {
                takeoverActive = false
                recovery.disarm()
            }
            return
        }
        if io.takeover(target) {
            if !target { recovery.disarm() }
            if takeoverActive != target {
                Self.logger.notice("合盖接管状态更新：\(target, privacy: .public)")
            }
            takeoverActive = target
            takeoverError = nil
        } else {
            if target && !takeoverActive { recovery.disarm() }
            if takeoverError == nil { Self.logger.error("无法更新合盖接管状态：\(target, privacy: .public)") }
            takeoverError = target ? "无法接管合盖策略，正在重试。" : "无法恢复系统合盖策略，正在重试。"
        }
    }

    private func resetCycle() {
        // 也要使手动请求失效，避免唤醒后继续执行超时兜底。
        generation += 1
        cycle.reset()
        confirmation = nil
        countdown.release()
        filter = SleepFilter()
        automaticSleepMayContinue = false
        if !waitingHolders.isEmpty { waitingHolders = [] }
        if isCountingDown { isCountingDown = false }
    }

    func poll(forceTakeoverUpdate: Bool = false) {
        let closed = enabled ? io.closed() : nil
        guard permitsSleepWork(lidClosed: closed, state: io.wakeState()) else { return }
        let now = io.now()
        if forceTakeoverUpdate || closed != lidClosed || nextDockCheck.map({ now >= $0 }) != false {
            cachedAC = enabled || keepAwakeMode == .powerAdapter ? io.powered() : nil
            cachedExternal = enabled ? io.external() : nil
            nextDockCheck = now + .seconds(closed == true ? 2 : 5)
        }
        let acPowered = cachedAC
        let requested = keepAwakeMode.applies(acPowered: acPowered)
        if keepAwakeRequested != requested { keepAwakeRequested = requested }
        updateKeepAwake(target: keepAwakeRequested, at: now)
        guard enabled else {
            updateTakeover(target: false, at: now)
            return
        }

        let previousClosed = lidClosed
        let previousDocked = isDocked
        let externalDisplay = cachedExternal
        let docked = DockState.isDocked(acPowered: acPowered, externalDisplay: externalDisplay)
        if lidClosed != closed { lidClosed = closed }
        if isDocked != docked { isDocked = docked }

        if closed == false || docked == true {
            if retry.attempts > 0 { sleepError = nil }
            if retry.attempts != 0 { retry = SleepRetry() }
        }
        if let deadline = confirmation, io.uptime() >= deadline, closed == true, docked == false {
            if canRetrySleep() { failedSleep(at: now) }
            else { confirmation = nil; cycle.enter(.assertionsReleased) }
        }
        let shouldTakeOver = closed != nil && docked == false && !retry.exhausted
        updateTakeover(target: shouldTakeOver, at: now, force: forceTakeoverUpdate)
        let managesLid = shouldTakeOver && takeoverActive && takeoverError == nil
        lidDisplay.update(lidClosed: managesLid && externalDisplay == false ? closed : nil)
        let eligible = closed == true && managesLid
        if !eligible && cycle.phase != .idle { resetCycle() }
        defer {
            let names = waitingHolders.map(\.processName).sorted().joined(separator: ",")
            let filtered = eligible ? allHolders.filter { !waitingHolders.contains($0) }.map(\.processName).joined(separator: ",") : ""
            let summary = "waiting=\(waitingHolders.count) mediaTap=\(allHolders.filter(\.mediaRemoteTap).count) transient=\(allHolders.filter(\.transient).count)"
            let decision = "lid=\(String(describing: closed)) dock=\(String(describing: docked)) takeover=\(takeoverActive) phase=\(cycle.phase) policy=\(policy.rawValue) awake=\(keepAwakeRequested) snapshot=\(assertionsAvailable) retry=\(retry.attempts) \(summary)"
            let detail = decision + " blockers=\(names) filtered=\(filtered)"
            if detail != lastDecision {
                Self.logger.notice("睡眠决策 \(decision, privacy: .public) 进程 \(names, privacy: .private) 已过滤 \(filtered, privacy: .private)")
                lastDecision = detail
            }
        }

        let entering = eligible && cycle.phase == .idle
        if entering {
            if previousDocked == true {
                cycle.enter(.undocked)
            } else if previousClosed == false {
                cycle.enter(.lidClosed)
            } else {
                cycle.enter(.assertionsReleased)
            }
        }

        if entering || cycle.deadlineReached(at: now, delay: releaseDelay) ||
            lastAssertionRead.map({ now >= $0 + (eligible || panelVisible ? Self.assertionInterval : .seconds(8)) }) != false {
            refreshAssertions(at: now)
        }

        guard eligible else { return }
        if delayMode == -1, lastPowerSettingsRead.map({ now >= $0 + Self.powerSettingsInterval }) != false {
            refreshPowerSettings()
        }

        let holders = blockers(at: now)
        if !holders.isEmpty || keepAwakeRequested {
            if retry.attempts != 0 { retry = SleepRetry(); sleepError = nil }
            confirmation = nil
            if cycle.phase == .requested { cycle.enter(.assertionsReleased) }
        }
        if keepAwakeRequested || !assertionsAvailable || !holders.isEmpty { automaticSleepMayContinue = false }
        updateWaitingHolders(assertionsAvailable && !keepAwakeRequested ? holders : [])
        let reason = cycle.sleepReason(
            hasHolders: assertionsAvailable ? !holders.isEmpty : nil,
            keepingAwake: keepAwakeRequested,
            at: now,
            delay: releaseDelay
        )

        let wasCountingDown = isCountingDown
        if case .countingDown = cycle.phase {
            if !isCountingDown { isCountingDown = true }
        } else if isCountingDown {
            isCountingDown = false
        }

        if case let .countingDown(since) = cycle.phase, reason == nil {
            if !wasCountingDown { filter.beganCountdown() }
            if !io.hold(countdown, since + releaseDelay) {
                sleepError = "倒计时保活失败，系统可能提前睡眠。"
            }
        } else { countdown.release() }

        if let reason, !isRequestingSleep {
            if let deadline = retry.deadline, now < deadline { return }
            cycle.markRequested()
            isCountingDown = false
            switch reason {
            case .lidClosed: requestSleep(label: "合盖睡眠", automatic: true)
            case .undocked: requestSleep(label: "退出外接屏供电后睡眠", automatic: true)
            case .assertionsReleased: requestSleep(label: "自动睡眠", automatic: true)
            }
        } else if isCountingDown && !wasCountingDown && reason == nil {
            io.notify("等待自动睡眠", "将在 \(releaseDelayMinutes) 分钟后自动睡眠。")
        }
    }

    private var releaseDelay: Duration {
        .seconds(Double(releaseDelayMinutes) * 60)
    }

    func refreshPanel() {
        if enabled { refreshAssertions(at: io.now()) }
        refreshPowerSettings()
    }

    private func refreshAssertions(at now: ContinuousClock.Instant) {
        lastAssertionRead = now
        let snapshot = io.holders()
        let available = snapshot != nil
        if assertionsAvailable != available { assertionsAvailable = available }
        let holders = snapshot ?? []
        if allHolders != holders { allHolders = holders }
    }

    private func updateWaitingHolders(_ holders: [SleepAssertions.Holder]) {
        guard waitingHolders != holders else { return }
        let previous = Set(waitingHolders.map(\.processName))
        waitingHolders = holders
        let names = Set(holders.map(\.processName))
        if !names.isEmpty && previous != names {
            io.notify("任务运行中，暂缓睡眠", names.sorted().joined(separator: "、"))
        }
    }

    private func blockers(at now: ContinuousClock.Instant) -> [SleepAssertions.Holder] {
        var updated = filter
        let result = updated.blockers(allHolders, mode: policy, rules: rules, now: now)
        if updated != filter { filter = updated }
        return result
    }

    private func failedSleep(at now: ContinuousClock.Instant) {
        confirmation = nil
        retry.failed(at: now)
        lastAssertionRead = nil
        if retry.exhausted {
            resetCycle()
            updateTakeover(target: false, at: now, force: true)
            sleepError = "三次未确认睡眠，本次合盖交由系统管理。"
        } else {
            cycle.enter(.lidClosed)
            sleepError = "未确认系统睡眠，将重新检查条件并重试。"
        }
        Self.logger.error("未确认睡眠，失败次数 \(self.retry.attempts)")
        io.notify("睡眠请求异常", sleepError ?? "")
    }

    private func canContinueAutomaticSleep() -> Bool {
        automaticSleepMayContinue && canRetrySleep()
    }

    private func canRetrySleep() -> Bool {
        guard enabled, takeoverActive, takeoverError == nil,
              io.closed() == true else { return false }
        let acPowered = io.powered()
        guard !keepAwakeMode.applies(acPowered: acPowered),
              DockState.isDocked(acPowered: acPowered, externalDisplay: io.external()) == false else {
            return false
        }
        refreshAssertions(at: io.now())
        return assertionsAvailable && blockers(at: io.now()).isEmpty
    }

    private func requestIsCurrent(_ id: Int) -> Bool {
        // 核验本身也可能发现睡眠并重置当前周期。
        guard id == generation, permitsSleepWork(lidClosed: lidClosed, state: io.wakeState()) else {
            return false
        }
        return id == generation
    }

    private func requestSleep(label: String, automatic: Bool = false) {
        guard !isRequestingSleep else { return }
        isRequestingSleep = true
        automaticSleepMayContinue = automatic
        sleepError = nil
        let requestGeneration = generation

        let submit = io.submit
        Task { [weak self] in
            let result = await submit {
                guard let self, self.requestIsCurrent(requestGeneration) else { return false }
                return !automatic || self.canContinueAutomaticSleep()
            }
            guard let self else { return }
            self.isRequestingSleep = false
            self.automaticSleepMayContinue = false

            guard self.requestIsCurrent(requestGeneration) else { return }
            if automatic && self.cycle.phase != .requested { return }
            switch result {
            case true:
                if automatic { self.confirmation = self.io.uptime() + .seconds(30) }
                self.lastAction = "\(label)已请求 · \(Date().formatted(date: .omitted, time: .shortened))"
            case false:
                if automatic {
                    if self.canRetrySleep() { self.failedSleep(at: self.io.now()) }
                    else { self.cycle.enter(.assertionsReleased) }
                    return
                }
                self.sleepError = "系统睡眠请求失败，详见系统日志。"
                self.io.notify("睡眠请求失败", "系统未接受睡眠请求，详见系统日志。")
            case nil:
                if automatic, self.cycle.phase == .requested {
                    self.cycle.enter(.assertionsReleased)
                    self.lastAssertionRead = nil
                }
            }
        }
    }
}
