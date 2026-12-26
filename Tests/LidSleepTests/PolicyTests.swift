import Testing
@testable import LidSleep

struct PolicyTests {
    typealias Holder = SleepAssertions.Holder
    let tap = "com.apple.audio.AudioTap-123.context.preventuseridlesleep"
    let now = ContinuousClock.now

    @Test func onlyKnownMediaTapIsFiltered() {
        var filter = SleepFilter()
        let media = Holder(processName: "coreaudiod", assertionName: tap, beneficiary: "MediaRemoteUIService")
        let others = [
            Holder(processName: "coreaudiod", assertionName: tap),
            Holder(processName: "coreaudiod", assertionName: tap, beneficiary: "Recorder"),
            Holder(processName: "coreaudiod", assertionName: "Recording", beneficiary: "MediaRemoteUIService"),
            Holder(processName: "Recorder", assertionName: tap, beneficiary: "MediaRemoteUIService")
        ]
        #expect(filter.blockers([media] + others, mode: .smart, rules: [:], now: now) == others)
        #expect(filter.blockers([media], mode: .smart, rules: ["coreaudiod": .wait], now: now) == [media])
    }

    @Test func tasksAndOverrides() {
        var filter = SleepFilter()
        let agent = Holder(processName: "Codex CLI", assertionName: "LidSleep Agent: Codex CLI")
        let pinned = Holder(processName: "render", assertionName: "Busy")
        let other = Holder(processName: "browser", assertionName: "WebRTC")
        let awake = Holder(processName: "caffeinate", assertionName: "keep awake")
        let result = filter.blockers([agent, other, pinned, awake], mode: .tasks, rules: ["render": .wait], now: now)
        #expect(result == [agent, pinned, awake])
        #expect(filter.blockers(result, mode: .smart, rules: ["render": .ignore], now: now) == [agent, awake])
    }

    @Test func transientGraceIsBoundedPerCycle() {
        var filter = SleepFilter()
        let handoff = [Holder(processName: "sharingd", assertionName: "Handoff")]
        func check(_ holders: [Holder], _ seconds: Int) -> [Holder] {
            filter.blockers(holders, mode: .smart, rules: [:], now: now + .seconds(seconds))
        }
        #expect(check(handoff, 0) == handoff)
        #expect(check(handoff, 29) == handoff)
        #expect(check(handoff, 30).isEmpty)
        #expect(check([], 31).isEmpty)
        #expect(check(handoff, 32).isEmpty)
        filter = SleepFilter()
        #expect(check(handoff, 33) == handoff)
        filter.beganCountdown()
        #expect(check(handoff, 34).isEmpty)
    }

    @Test func retryBudget() {
        var retry = SleepRetry()
        retry.failed(at: now)
        #expect(retry.deadline == now + .seconds(5))
        retry.failed(at: now + .seconds(5))
        #expect(retry.deadline == now + .seconds(20))
        retry.failed(at: now + .seconds(20))
        #expect(retry.exhausted)
        #expect(retry.deadline == nil)
    }

    @Test func ambiguousDocking() {
        #expect(DockState.isDocked(acPowered: nil, externalDisplay: true) == nil)
        #expect(DockState.isDocked(acPowered: true, externalDisplay: nil) == nil)
        #expect(DockState.isDocked(acPowered: false, externalDisplay: nil) == false)
        #expect(DockState.isDocked(acPowered: true, externalDisplay: true) == true)
    }
}
