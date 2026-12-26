/// 一次连续的、由应用处理的合盖周期。时间使用单调时钟。
struct LidSleepCycle {
    enum Reason: Equatable {
        case lidClosed
        case undocked
        case assertionsReleased
    }

    enum Phase: Equatable {
        case idle
        case entering(Reason)
        case waiting
        case countingDown(since: ContinuousClock.Instant)
        case requested
    }

    private(set) var phase = Phase.idle

    mutating func reset() {
        phase = .idle
    }

    mutating func enter(_ reason: Reason) {
        phase = .entering(reason)
    }

    func deadlineReached(at now: ContinuousClock.Instant, delay: Duration) -> Bool {
        guard case let .countingDown(since) = phase else { return false }
        return now >= since + delay
    }

    mutating func sleepReason(
        hasHolders: Bool?, keepingAwake: Bool = false, at now: ContinuousClock.Instant, delay: Duration
    ) -> Reason? {
        guard phase != .idle else { return nil }
        if keepingAwake {
            phase = .waiting
            return nil
        }
        guard phase != .requested else { return nil }

        guard let hasHolders else {
            if case .countingDown = phase { phase = .waiting }
            return nil
        }
        if hasHolders {
            phase = .waiting
            return nil
        }

        switch phase {
        case let .entering(reason) where reason != .assertionsReleased:
            return reason
        case .entering, .waiting:
            phase = .countingDown(since: now)
        case .idle, .countingDown, .requested:
            break
        }

        return deadlineReached(at: now, delay: delay) ? .assertionsReleased : nil
    }

    mutating func markRequested() {
        phase = .requested
    }
}
