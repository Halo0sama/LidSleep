import Foundation
import Darwin
import IOKit
import IOKit.pwr_mgt

enum KeepAwakeMode: String {
    case off
    case always
    case powerAdapter

    func applies(acPowered: Bool?) -> Bool {
        switch self {
        case .off: return false
        case .always: return true
        case .powerAdapter: return acPowered == true
        }
    }
}

/// 读取当前「阻止系统空闲睡眠」类断言——harness 应用「运行时防止系统休眠」的载体。
/// 实测：ZCode/ChatGPT（Electron）持 NoIdleSleepAssertion，UURemote 持 PreventUserIdleSystemSleep。
/// 决策规则：合盖且非 docked 时，此类断言非空 → 保持运行；全部释放 → 自动睡眠。
enum SleepAssertions {
    static let countdownName = "LidSleep Countdown"
    static let keepAwakeName = "LidSleep Keep Awake"
    private static let agentAssertionPrefix = "LidSleep Agent: "

    struct Holder: Equatable {
        let processName: String
        let assertionName: String
        var beneficiary: String? = nil
        var agent: Bool { assertionName.hasPrefix(SleepAssertions.agentAssertionPrefix) }
        var mediaRemoteTap: Bool {
            processName == "coreaudiod" && beneficiary == "MediaRemoteUIService" &&
            assertionName.hasPrefix("com.apple.audio.AudioTap-") &&
            assertionName.hasSuffix(".context.preventuseridlesleep")
        }
        var transient: Bool {
            (processName == "sharingd" && assertionName == "Handoff") ||
            (processName == "usernoted" && assertionName == "com.apple.usernoted.add-notification") ||
            (processName == "apsd" && assertionName.hasPrefix("com.apple.apsd-keepalive-"))
        }
    }

    /// 参与决策的断言类型（IOPMLib.h：仅这些能表达「别让系统睡」）
    private static let blockingTypes: Set<String> = [
        "PreventUserIdleSystemSleep",
        "NoIdleSleepAssertion",     // 旧别名，Electron 系应用在用
        "PreventSystemSleep",       // 10.9 已废弃，若出现仍计入
    ]

    /// 系统簿记断言（不代表任务在跑），忽略
    private static let ignoredNames: Set<String> = [
        "Powerd - Prevent sleep while display is on",
    ]

    /// nil 表示无法读取，空数组表示确认没有有效持锁。
    static func currentHolders() -> [Holder]? {
        var rawDict: Unmanaged<CFDictionary>?
        let kr = IOPMCopyAssertionsByProcess(&rawDict)
        guard kr == kIOReturnSuccess, let cfDict = rawDict?.takeRetainedValue() else { return nil }

        var holders: [Holder] = []
        let dict = cfDict as NSDictionary
        for (key, value) in dict {
            guard let pidNumber = key as? NSNumber, let assertions = value as? [[String: Any]] else { continue }
            var process: String?
            for assertion in assertions {
                let type = assertion[kIOPMAssertionTypeKey as String] as? String ?? ""
                let name = assertion[kIOPMAssertionNameKey as String] as? String ?? ""
                guard blockingTypes.contains(type) else { continue }
                guard !ignoredNames.contains(name) else { continue }
                guard pidNumber.int32Value != getpid() || (name != keepAwakeName && name != countdownName) else { continue }
                let level = assertion[kIOPMAssertionLevelKey as String] as? NSNumber
                guard level?.uint32Value != UInt32(kIOPMAssertionLevelOff) else { continue }
                let owner = process ?? processName(pid: pidNumber.int32Value)
                process = owner
                let displayName = name.hasPrefix(agentAssertionPrefix) ? String(name.dropFirst(agentAssertionPrefix.count)) : owner
                let beneficiary = (assertion["AssertionOnBehalfOfPID"] as? NSNumber).map { processName(pid: $0.int32Value) }
                holders.append(Holder(processName: displayName, assertionName: name.isEmpty ? type : name, beneficiary: beneficiary))
            }
        }
        return holders.sorted { ($0.processName, $0.assertionName) < ($1.processName, $1.assertionName) }
    }

    /// 进程名：proc_pidpath 取二进制末段（powerd → "powerd"）
    private static func processName(pid: pid_t) -> String {
        var path = [CChar](repeating: 0, count: 4096)
        if proc_pidpath(pid, &path, UInt32(path.count)) > 0 {
            let terminated = path.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
            return URL(fileURLWithPath: String(decoding: terminated, as: UTF8.self)).lastPathComponent
        }
        return "pid \(pid)"
    }
}
