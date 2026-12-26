import Foundation
import IOKit
import IOKit.pwr_mgt
import os
import Synchronization

@MainActor
final class LidDisplayController {
    enum Command: Equatable {
        case sleep
        case wake
    }

    private let perform: @MainActor (Command) async -> Bool
    private var target: Command?
    private var attempted: Command?
    private var needsWake = false
    private(set) var pendingRequest: Task<Void, Never>?

    init(perform: @escaping @MainActor (Command) async -> Bool = DisplayPower.perform) {
        self.perform = perform
    }

    /// nil 表示暂时交还系统显示策略，例如停用合盖监控或进入原生闭盖模式。
    func update(lidClosed: Bool?) {
        let command: Command? = lidClosed.map { $0 ? .sleep : .wake }
        guard command != target else { return }
        target = command
        if command == nil { attempted = nil }

        guard pendingRequest == nil, command != nil else { return }
        pendingRequest = Task { [weak self] in
            await self?.applyTarget()
        }
    }

    /// 串行完成屏幕操作，再处理最新的盖子状态。
    private func applyTarget() async {
        defer { pendingRequest = nil }
        while let target, target != attempted {
            attempted = target
            switch target {
            case .sleep:
                needsWake = await perform(.sleep)
            case .wake:
                if needsWake {
                    needsWake = false
                    _ = await perform(.wake)
                }
            }
        }
    }
}

enum DisplayPower {
    private static let logger = Logger(subsystem: "com.halo.lidsleep", category: "display")
    private static let activityID = Mutex<IOPMAssertionID>(0)

    @MainActor
    static func perform(_ command: LidDisplayController.Command) async -> Bool {
        // pmset 的显示器睡眠请求影响所有屏幕，外接屏交由 macOS 管理。
        guard LidReader.readLidClosed() == (command == .sleep),
              DockState.hasExternalDisplay() == false else { return false }

        switch command {
        case .sleep:
            return await SleepController.sleepDisplayNow()
        case .wake:
            return await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let result = activityID.withLock { assertionID in
                        IOPMAssertionDeclareUserActivity("LidSleep: Lid Opened" as CFString, kIOPMUserActiveLocal, &assertionID)
                    }
                    logger.notice("开盖唤醒显示器请求返回：\(result, privacy: .public)")
                    continuation.resume(returning: result == kIOReturnSuccess)
                }
            }
        }
    }
}
