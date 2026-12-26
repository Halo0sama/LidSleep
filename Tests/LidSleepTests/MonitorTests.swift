import Foundation
import Testing
@testable import LidSleep

@MainActor
struct MonitorTests {
    private final class Rig {
        var now = ContinuousClock.now
        var uptime = SuspendingClock.now
        var wakeState = SystemWake.full
        var closed = false
        var docked = false
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        var holders: [SleepAssertions.Holder]? = []
        var results = [Bool]()
        var requests = 0
        var beforeFallback: (() -> Void)?
        var fallbacks = 0
        var notices = [String]()
        var holds = [ContinuousClock.Instant]()
        var takeovers = [Bool]()

        @MainActor func monitor() -> LidMonitor {
            var io = MonitorIO()
            io.defaults = defaults
            io.defaults.register(defaults: ["lidSleepReleaseDelay": 5, "lidSleepKeepAwakeMode": "off"])
            io.now = { self.now }
            io.uptime = { self.uptime }
            io.wakeState = { self.wakeState }
            io.closed = { self.closed }
            io.powered = { self.docked }
            io.external = { self.docked }
            io.holders = { self.holders }
            io.takeover = { self.takeovers.append($0); return true }
            io.arm = { _ in true }
            io.hold = { _, end in self.holds.append(end); return true }
            io.display = { _ in true }
            io.notify = { title, _ in self.notices.append(title) }
            io.submit = { check in
                guard check() else { return nil }
                self.requests += 1
                if let beforeFallback = self.beforeFallback {
                    beforeFallback()
                    guard check() else { return nil }
                    self.fallbacks += 1
                }
                return self.results.isEmpty ? false : self.results.removeFirst()
            }
            return LidMonitor(io: io)
        }

        @MainActor func tick(_ m: LidMonitor, _ seconds: Int) async {
            now += .seconds(seconds)
            uptime += .seconds(seconds)
            m.poll()
            while m.isRequestingSleep { await Task.yield() }
        }
    }

    @Test func failedSleepHandsBackUntilOpen() async {
        let r = Rig(), m = r.monitor()
        await r.tick(m, 0)
        r.closed = true
        await r.tick(m, 1)
        await r.tick(m, 4)
        #expect(r.requests == 1)
        await r.tick(m, 1)
        #expect(r.requests == 2)
        await r.tick(m, 15)
        await r.tick(m, 3600)
        #expect(r.requests == 3)
        #expect(r.takeovers.last == false && !m.takeoverActive)
        r.closed = false
        await r.tick(m, 1)
        #expect(m.takeoverActive)
    }

    @Test func newAgentInterruptsRetryThenCountdownIsProtected() async {
        let r = Rig(), m = r.monitor()
        await r.tick(m, 0)
        r.closed = true
        await r.tick(m, 1)
        r.holders = [.init(processName: "ZCode", assertionName: "LidSleep Agent: ZCode")]
        await r.tick(m, 5)
        #expect(r.requests == 1 && m.waitingHolders.count == 1)
        r.holders = []
        await r.tick(m, 2)
        #expect(r.holds.last == r.now + .seconds(300))
        await r.tick(m, 299)
        #expect(r.requests == 1)
        await r.tick(m, 1)
        #expect(r.requests == 2)
    }

    @Test func acceptedButUnconfirmedRequestRetries() async {
        let r = Rig(), m = r.monitor()
        r.results = [true, true]
        await r.tick(m, 0)
        r.closed = true
        await r.tick(m, 1)
        await r.tick(m, 30)
        await r.tick(m, 5)
        #expect(r.requests == 2)
        m.powerChanged(.sleep)
        r.now += .seconds(100)
        await r.tick(m, 0)
        m.powerChanged(.wake)
        await r.tick(m, 1)
        #expect(r.requests == 2 && m.isCountingDown)
    }

    @Test func openLidPredictsActualPolicy() async {
        let r = Rig(), m = r.monitor()
        r.holders = [.init(processName: "coreaudiod", assertionName: "com.apple.audio.AudioTap-test.context.preventuseridlesleep", beneficiary: "MediaRemoteUIService")]
        await r.tick(m, 0)
        #expect(m.statusLine == "合盖后立即睡眠")
        #expect(m.statusDetail == nil)
        r.holders?.append(.init(processName: "ChatGPT", assertionName: "Electron"))
        await r.tick(m, 8)
        #expect(m.statusLine == "合盖后继续运行")
        #expect(m.statusDetail?.contains("ChatGPT") == true)
        #expect(m.statusDetail?.contains("5 分钟") == true)
        m.policy = .tasks
        #expect(m.statusLine == "合盖后立即睡眠")
        m.setRule(.wait, for: "ChatGPT")
        #expect(m.statusLine == "合盖后继续运行")
        m.setRule(.ignore, for: "ChatGPT")
        #expect(m.statusLine == "合盖后立即睡眠")
        #expect(r.requests == 0)
        r.closed = true
        await r.tick(m, 1)
        #expect(r.requests == 1)
    }

    @Test func previewDoesNotUseUpGracePeriod() async {
        let r = Rig(), m = r.monitor()
        r.holders = [.init(processName: "sharingd", assertionName: "Handoff")]
        await r.tick(m, 0)
        #expect(m.statusDetail?.contains("30 秒") == true)
        await r.tick(m, 90)
        #expect(m.statusLine == "合盖后继续运行")
        r.closed = true
        await r.tick(m, 1)
        #expect(m.waitingHolders.count == 1 && r.requests == 0)
    }

    @Test func mixedAudioRequestsHaveOneAccurateRow() async {
        let r = Rig(), m = r.monitor()
        let tap = SleepAssertions.Holder(processName: "coreaudiod",
            assertionName: "com.apple.audio.AudioTap-test.context.preventuseridlesleep",
            beneficiary: "MediaRemoteUIService")
        r.holders = [tap, .init(processName: "coreaudiod", assertionName: "recording")]
        await r.tick(m, 0)
        #expect(m.appRows.count == 1)
        #expect(m.appRows.first?.detail.contains("2 项请求中 1 项生效") == true)
        #expect(m.willWait)
        r.closed = true
        await r.tick(m, 1)
        #expect(m.waitingHolders.count == 1)
        r.holders = [tap]
        await r.tick(m, 2)
        #expect(m.isCountingDown && !m.willWait)
        #expect(m.appRows.first?.effects == [.media])
        #expect(m.appRows.first?.detail.contains("不等待") == true)
    }

    @Test func savedRuleIsInertUntilRequestReturns() async {
        let r = Rig(), m = r.monitor()
        m.policy = .tasks
        m.setRule(.wait, for: "render")
        await r.tick(m, 0)
        #expect(m.appRows.first?.detail.contains("无请求") == true)
        #expect(m.statusLine == "合盖后立即睡眠")
        r.holders = [.init(processName: "render", assertionName: "working")]
        await r.tick(m, 8)
        #expect(m.willWait)
        m.setRule(.ignore, for: "render")
        #expect(m.appRows.first?.effects == [.ignored])
        #expect(!m.willWait)
        m.setRule(.automatic, for: "render")
        #expect(m.appRows.first?.effects == [.tasksOnly])
        #expect(!m.willWait)
        m.policy = .smart
        #expect(m.willWait)
        r.holders = []
        await r.tick(m, 8)
        #expect(m.appRows.isEmpty)
    }

    @Test func legacyOverlapAndChangingRulesPersist() {
        let r = Rig()
        r.defaults.set(["A"], forKey: "lidSleepTrusted")
        r.defaults.set(["A"], forKey: "lidSleepIgnoredApps")
        let m = r.monitor()
        #expect(m.rules["A"] == .ignore)
        m.setRule(.wait, for: "A")
        #expect(r.monitor().rules["A"] == .wait)
        m.setRule(.ignore, for: "A")
        #expect(r.monitor().rules["A"] == .ignore)
        m.setRule(.automatic, for: "A")
        #expect(r.monitor().rules.isEmpty)
    }

    @Test func perAppImpactRespectsSystemControlAndUnknownSnapshot() async {
        let r = Rig(), m = r.monitor()
        m.setRule(.wait, for: "render")
        r.holders = [.init(processName: "render", assertionName: "working")]
        r.docked = true
        await r.tick(m, 0)
        #expect(!m.willWait && m.appRows.first?.context == .system)
        r.docked = false
        r.holders = nil
        await r.tick(m, 8)
        #expect(!m.willWait && m.appRows.first?.context == .unknown)
        #expect(m.statusLine != "合盖后立即睡眠")
    }

    @Test func ignoringOneOfTwoAppsDoesNotPromiseImmediateSleep() async {
        let r = Rig(), m = r.monitor()
        r.holders = [.init(processName: "A", assertionName: "awake"),
                     .init(processName: "B", assertionName: "awake")]
        await r.tick(m, 0)
        #expect(m.ruleHint.contains("仍会等其他应用"))
        m.setRule(.ignore, for: "A")
        #expect(m.ruleHint.contains("忽略 B 后合盖会立即睡眠"))
        #expect(m.statusLine == "合盖后继续运行")
        #expect(m.appRows.map(\.name) == ["B", "A"])
        #expect(m.statusDetail?.contains("B") == true)
        m.setRule(.ignore, for: "B")
        #expect(!m.ruleHint.contains("立即睡眠"))
        #expect(m.statusLine == "合盖后立即睡眠")
        r.closed = true
        await r.tick(m, 1)
        #expect(r.requests == 1)
    }

    @Test func repeatedDarkWakesCannotTriggerRetriesOrHandBack() async {
        let r = Rig(), m = r.monitor()
        r.results = [true]
        await r.tick(m, 0)
        r.closed = true
        await r.tick(m, 1)
        m.powerChanged(.sleep)
        let writes = r.takeovers
        // 昨晚 22:31–22:35 的模式。CPU 每次恢复约 10 秒，中间睡眠约 27 秒。
        for _ in 0..<8 {
            r.now += .seconds(27)
            r.wakeState = .dark
            await r.tick(m, 0)
            m.powerChanged(.changed)
            await r.tick(m, 10)
        }
        await r.tick(m, 65)
        #expect(r.requests == 1)
        #expect(r.takeovers == writes && m.takeoverActive)
        #expect(r.holds.isEmpty && r.notices.isEmpty && m.lastError == nil)
        r.wakeState = .full
        r.closed = false
        m.powerChanged(.wake)
        await r.tick(m, 1)
        #expect(m.lidClosed == false && m.statusLine == "合盖后立即睡眠")
        r.closed = true
        await r.tick(m, 1)
        #expect(r.requests == 2)
    }

    @Test func darkWakeWithoutWillSleepCancelsConfirmation() async {
        let r = Rig(), m = r.monitor()
        r.results = [true]
        await r.tick(m, 0)
        r.closed = true
        await r.tick(m, 1)
        r.wakeState = .dark
        await r.tick(m, 35)
        await r.tick(m, 600)
        #expect(r.requests == 1 && r.notices.isEmpty)
        #expect(m.takeoverActive && m.lastError == nil)
        // 没收到 didWake 时，恢复完整图形能力也能重新开始合盖周期。
        r.wakeState = .full
        await r.tick(m, 1)
        #expect(m.isCountingDown && r.requests == 1)
        r.holders = [.init(processName: "Agent", assertionName: "LidSleep Agent: Agent")]
        await r.tick(m, 300)
        #expect(m.waitingHolders.count == 1 && r.requests == 1)
    }

    @Test func missingCapabilitiesAndNotificationsUseClockGap() async {
        let r = Rig(), m = r.monitor()
        r.results = [true]
        await r.tick(m, 0)
        r.closed = true
        await r.tick(m, 1)
        r.wakeState = .unknown
        r.now += .seconds(927)
        await r.tick(m, 2)
        await r.tick(m, 45)
        #expect(r.requests == 1 && r.notices.isEmpty && m.lastError == nil)
        r.closed = false
        await r.tick(m, 1)
        #expect(m.lidClosed == false && m.takeoverActive)
    }

    @Test func sleepingDuringCountdownCannotReplayExpiredDeadline() async {
        let r = Rig(), m = r.monitor()
        r.closed = true
        await r.tick(m, 0)
        #expect(m.isCountingDown)
        r.now += .seconds(927)
        r.wakeState = .dark
        await r.tick(m, 1)
        #expect(!m.isCountingDown && r.requests == 0)
        r.wakeState = .full
        await r.tick(m, 1)
        #expect(m.isCountingDown && r.holds.last == r.now + .seconds(300))
        #expect(r.requests == 0)
    }

    @Test func maintenanceBetweenAttemptsSuppressesFallback() async {
        let r = Rig(), m = r.monitor()
        r.beforeFallback = { [weak r] in r?.wakeState = .dark }
        await r.tick(m, 0)
        r.closed = true
        await r.tick(m, 1)
        await r.tick(m, 70)
        #expect(r.requests == 1 && r.fallbacks == 0)
        #expect(r.notices.isEmpty && m.takeoverActive)
    }

    @Test func cancelledSleepWhileContinuouslyAwakeStillHasRetryLimit() async {
        let r = Rig(), m = r.monitor()
        r.results = [true, true, true]
        await r.tick(m, 0)
        r.closed = true
        for (index, delay) in [1, 5, 15].enumerated() {
            await r.tick(m, delay)
            #expect(r.requests == index + 1)
            m.powerChanged(.sleep)
            await r.tick(m, 29)
            #expect(r.notices.count == index)
            await r.tick(m, 1)
        }
        #expect(!m.takeoverActive && r.requests == 3 && r.notices.count == 3)
    }

    @Test func decodesRootDomainCapabilities() {
        #expect(SystemWake(capabilities: 15) == .full)
        #expect(SystemWake(capabilities: 9) == .dark)
        #expect(SystemWake(capabilities: 1) == .dark)
        #expect(SystemWake(capabilities: 0) == .transition)
        #expect(SystemWake(capabilities: nil) == .unknown)
    }

    @Test func wakeNotificationDoesNotOverrideDarkCapabilities() async {
        let r = Rig(), m = r.monitor()
        await r.tick(m, 0)
        m.powerChanged(.sleep)
        r.closed = true
        r.wakeState = .dark
        m.powerChanged(.wake)
        r.wakeState = .unknown
        await r.tick(m, 60)
        #expect(r.requests == 0 && r.holds.isEmpty && m.lastError == nil)
        m.powerChanged(.wake)
        r.closed = false
        await r.tick(m, 1)
        #expect(m.statusLine == "合盖后立即睡眠")
    }
}
