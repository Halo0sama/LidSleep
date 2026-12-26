import Foundation
import IOKit

/// CLI 探测模式：`LidSleep --probe`
/// 只读，不修改任何系统状态；打印盖子状态源、docked 判定与防休眠断言。
enum LidProbe {
    static func run() {
        print("LidSleep probe v3（只读）：")
        print("—— 状态源 ——")
        print("IOPMrootDomain.AppleClamshellState        = \(describe("IOPMrootDomain", "AppleClamshellState"))")
        print("IOPMrootDomain.AppleClamshellCausesSleep  = \(describe("IOPMrootDomain", "AppleClamshellCausesSleep"))")
        print("AppleSmartBattery.ExternalConnected       = \(describe("AppleSmartBattery", "ExternalConnected"))")

        print("系统唤醒状态 = \(SystemWake.read().rawValue)")
        let ac = DockState.isACPowered()
        let external = DockState.hasExternalDisplay()
        let docked = DockState.isDocked(acPowered: ac, externalDisplay: external)
        print("Dock 判定：AC=\(describe(ac)) 外接屏=\(describe(external)) → docked=\(describe(docked))")

        print("—— 防休眠断言（可拒绝睡眠的决策依据）——")
        if let holders = SleepAssertions.currentHolders() {
            if holders.isEmpty { print("（当前无有效断言）") }
            for holder in holders { print("  持锁：\(holder.processName) — \(holder.assertionName) 委托方=\(holder.beneficiary ?? "-") 系统音频过滤=\(holder.mediaRemoteTap)") }
        } else {
            print("（读取失败）")
        }

        print("—— 盖子状态每秒轮询（10 次）——")
        for i in 1...10 {
            let closed = LidReader.readLidClosed()
            let text = closed.map { $0 ? "盖子已合上" : "盖子打开" } ?? "读取失败"
            print("[\(i)/10] \(text)")
            usleep(1_000_000)
        }
        print("probe 完成")
    }

    private static func describe(_ value: Bool?) -> String {
        value.map { $0 ? "true" : "false" } ?? "未知"
    }

    private static func describe(_ serviceName: String, _ key: String) -> String {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(serviceName))
        guard service != 0 else { return "（服务不存在）" }
        defer { IOObjectRelease(service) }
        guard let raw = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0) else {
            return "（属性不存在）"
        }
        let value = raw.takeRetainedValue()
        if let number = value as? NSNumber { return number.boolValue ? "Yes" : "No" }
        return "\(value)"
    }
}
