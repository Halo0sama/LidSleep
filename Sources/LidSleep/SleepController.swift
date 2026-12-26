import Foundation
import IOKit
import IOKit.pwr_mgt
import os
import Synchronization

/// 触发系统普通睡眠。系统调用失败或超时后，重新确认条件再尝试 pmset。
enum SleepController {
    private static let logger = Logger(subsystem: "com.halo.lidsleep", category: "sleep")
    private static let ioPMInFlight = Mutex(false)
    private static let timeout: TimeInterval = 8

    /// nil 表示睡眠条件已改变，未继续提交请求。
    @MainActor
    static func sleepNow(shouldProceed: @MainActor () -> Bool) async -> Bool? {
        guard shouldProceed() else { return nil }

        switch await runWithTimeout(seconds: timeout, operation: requestIOPMSleep) {
        case true: return true
        case false: logger.error("IOPMSleepSystem 未接受睡眠请求")
        case nil: logger.error("IOPMSleepSystem 超时")
        }

        guard shouldProceed() else { return nil }
        logger.notice("兜底：/usr/bin/pmset sleepnow")
        return await runPMSet("sleepnow")
    }

    static func sleepDisplayNow() async -> Bool {
        await runPMSet("displaysleepnow")
    }

    private static func runPMSet(_ command: String) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: performPMSet(command))
            }
        }
    }

    private static func requestIOPMSleep() -> Bool {
        let acquired = ioPMInFlight.withLock { inFlight in
            guard !inFlight else { return false }
            inFlight = true
            return true
        }
        guard acquired else { return false }
        defer { ioPMInFlight.withLock { $0 = false } }

        let port = IOPMFindPowerManagement(kIOMainPortDefault)
        guard port != 0 else {
            logger.error("IOPMFindPowerManagement 返回空端口")
            return false
        }
        defer { IOServiceClose(port) }
        let result = IOPMSleepSystem(port)
        logger.notice("IOPMSleepSystem 返回 kr=\(result, privacy: .public)")
        return result == kIOReturnSuccess
    }

    private static func performPMSet(_ command: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = [command]

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            logger.error("pmset \(command, privacy: .public) 启动失败：\(String(describing: error), privacy: .public)")
            return false
        }
        guard exited.wait(timeout: .now() + timeout) == .success else {
            if process.isRunning { process.terminate() }
            logger.error("pmset \(command, privacy: .public) 等待退出超时")
            return false
        }
        logger.notice("pmset \(command, privacy: .public) 退出码=\(process.terminationStatus, privacy: .public)")
        return process.terminationReason == .exit && process.terminationStatus == 0
    }

    /// 等待首个结果。超时后系统调用仍可能在工作线程上返回。
    static func runWithTimeout(seconds: TimeInterval, operation: @escaping @Sendable () -> Bool) async -> Bool? {
        let (results, continuation) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let watchdog = DispatchWorkItem { continuation.finish() }
        let queue = DispatchQueue.global(qos: .userInitiated)
        queue.asyncAfter(deadline: .now() + seconds, execute: watchdog)
        queue.async {
            continuation.yield(operation())
            continuation.finish()
        }

        var iterator = results.makeAsyncIterator()
        let result = await iterator.next()
        watchdog.cancel()
        return result
    }
}
