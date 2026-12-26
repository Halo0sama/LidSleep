import Dispatch
import Synchronization
import Testing
@testable import LidSleep

struct LidSleepCycleTests {
    private let start = ContinuousClock.now

    @Test(arguments: [LidSleepCycle.Reason.lidClosed, .undocked])
    func sleepingImmediatelyRequiresAnAssertionSnapshot(reason: LidSleepCycle.Reason) {
        var cycle = LidSleepCycle()
        cycle.enter(reason)

        let delay = Duration.seconds(60)
        #expect(cycle.sleepReason(hasHolders: nil, at: start, delay: delay) == nil)
        #expect(cycle.sleepReason(hasHolders: false, at: start, delay: delay) == reason)
    }

    @Test func newAssertionsRestartTheReleaseDelay() {
        var cycle = LidSleepCycle()
        cycle.enter(.lidClosed)

        let delay = Duration.seconds(60)
        #expect(cycle.sleepReason(hasHolders: true, at: start, delay: delay) == nil)
        #expect(cycle.sleepReason(hasHolders: false, at: start, delay: delay) == nil)
        #expect(cycle.sleepReason(hasHolders: true, at: start + delay, delay: delay) == nil)
        #expect(cycle.sleepReason(hasHolders: false, at: start + delay, delay: delay) == nil)
        #expect(cycle.sleepReason(hasHolders: false, at: start + delay * 2, delay: delay) == .assertionsReleased)
    }

    @Test func failedAssertionReadAtDeadlineDefersSleep() {
        var cycle = LidSleepCycle()
        cycle.enter(.lidClosed)

        let delay = Duration.seconds(60)
        #expect(cycle.sleepReason(hasHolders: true, at: start, delay: delay) == nil)
        #expect(cycle.sleepReason(hasHolders: false, at: start, delay: delay) == nil)
        #expect(cycle.deadlineReached(at: start + delay, delay: delay))
        #expect(cycle.sleepReason(hasHolders: nil, at: start + delay, delay: delay) == nil)
        #expect(cycle.sleepReason(hasHolders: false, at: start + delay, delay: delay) == nil)
    }

    @Test func zeroDelaySleepsOnReleaseAndRequestsOncePerCycle() {
        var cycle = LidSleepCycle()
        cycle.enter(.lidClosed)

        #expect(cycle.sleepReason(hasHolders: true, at: start, delay: .zero) == nil)
        #expect(cycle.sleepReason(hasHolders: false, at: start, delay: .zero) == .assertionsReleased)
        cycle.markRequested()
        #expect(cycle.sleepReason(hasHolders: false, at: start, delay: .zero) == nil)
        cycle.reset()
        cycle.enter(.lidClosed)
        #expect(cycle.sleepReason(hasHolders: false, at: start, delay: .zero) == .lidClosed)
    }

    @Test func resettingTheCycleDiscardsTheCountdown() {
        var cycle = LidSleepCycle()
        cycle.enter(.assertionsReleased)

        let delay = Duration.seconds(60)
        #expect(cycle.sleepReason(hasHolders: false, at: start, delay: delay) == nil)
        cycle.reset()
        #expect(cycle.sleepReason(hasHolders: false, at: start + delay, delay: delay) == nil)
    }

    @Test func keepAwakeSuspendsLidSleepUntilTheModeStopsApplying() {
        var cycle = LidSleepCycle()
        cycle.enter(.lidClosed)
        let delay = Duration.seconds(60)

        #expect(cycle.sleepReason(hasHolders: false, keepingAwake: true, at: start, delay: delay) == nil)
        #expect(cycle.sleepReason(hasHolders: false, at: start, delay: delay) == nil)
        #expect(cycle.deadlineReached(at: start + delay, delay: delay))
        #expect(cycle.sleepReason(hasHolders: nil, keepingAwake: true, at: start + delay, delay: delay) == nil)
        #expect(cycle.sleepReason(hasHolders: false, at: start + delay, delay: delay) == nil)
        #expect(cycle.sleepReason(hasHolders: false, at: start + delay * 2, delay: delay) == .assertionsReleased)
    }
}

struct KeepAwakeModeTests {
    @Test(arguments: [true, false, nil] as [Bool?])
    func modeUsesCurrentPowerSource(acPowered: Bool?) {
        #expect(!KeepAwakeMode.off.applies(acPowered: acPowered))
        #expect(KeepAwakeMode.always.applies(acPowered: acPowered))
        #expect(KeepAwakeMode.powerAdapter.applies(acPowered: acPowered) == (acPowered == true))
    }
}

@MainActor
struct LidDisplayControllerTests {
    @Test func sleepsAndWakesOncePerLidCycle() async {
        var commands: [LidDisplayController.Command] = []
        let controller = LidDisplayController { command in
            commands.append(command)
            return true
        }

        for lidClosed in [false, true, true, false, false] {
            controller.update(lidClosed: lidClosed)
            await controller.pendingRequest?.value
        }

        #expect(commands == [.sleep, .wake])
    }

    @Test func reopeningDuringDisplaySleepQueuesWakeAfterIt() async {
        let (started, startSignal) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let (finished, finishSignal) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        var commands: [LidDisplayController.Command] = []
        let controller = LidDisplayController { command in
            commands.append(command)
            if command == .sleep {
                startSignal.yield(true)
                var iterator = finished.makeAsyncIterator()
                _ = await iterator.next()
            }
            return true
        }

        controller.update(lidClosed: true)
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()
        controller.update(lidClosed: false)
        #expect(commands == [.sleep])

        finishSignal.finish()
        startSignal.finish()
        await controller.pendingRequest?.value
        #expect(commands == [.sleep, .wake])
    }

    @Test func handingDisplayBackToTheSystemCancelsQueuedSleep() async {
        var commands: [LidDisplayController.Command] = []
        let controller = LidDisplayController { command in
            commands.append(command)
            return true
        }

        controller.update(lidClosed: true)
        controller.update(lidClosed: nil)
        await controller.pendingRequest?.value
        #expect(commands.isEmpty)
    }

    @Test func skippedSleepDoesNotRequestWake() async {
        var commands: [LidDisplayController.Command] = []
        let controller = LidDisplayController { command in
            commands.append(command)
            return false
        }

        controller.update(lidClosed: true)
        await controller.pendingRequest?.value
        controller.update(lidClosed: false)
        await controller.pendingRequest?.value

        #expect(commands == [.sleep])
    }
}

struct SleepControllerTests {
    @Test func watchdogReturnsBeforeTheBlockingOperationFinishes() async {
        let allowOperationToReturn = DispatchSemaphore(value: 0)
        let operationFinished = Mutex(false)
        defer { allowOperationToReturn.signal() }

        let result = await SleepController.runWithTimeout(seconds: 0.05) {
            _ = allowOperationToReturn.wait(timeout: .now() + 2)
            operationFinished.withLock { $0 = true }
            return true
        }

        #expect(result == nil)
        #expect(!operationFinished.withLock { $0 })
    }

    @Test(arguments: [true, false])
    func watchdogPreservesCompletedResult(value: Bool) async {
        let result = await SleepController.runWithTimeout(seconds: 2) { value }
        #expect(result == value)
    }
}

struct SystemPowerSettingsTests {
    @Test func parsesWhitespaceAndKeepsDisabledTimers() {
        let config = "SleepDisabled\t\t1\n sleep\t1 (sleep prevented by powerd)\n  displaysleep  0\n"
        let values = SystemPowerSettings.parse(config)

        #expect(values.systemSleepMinutes == 1)
        #expect(values.displaySleepMinutes == 0)
    }

    @Test func invalidTimersAreUnavailable() {
        let values = SystemPowerSettings.parse("sleep -1\ndisplaysleep unknown")

        #expect(values == SystemPowerSettings.unavailable)
    }
}
