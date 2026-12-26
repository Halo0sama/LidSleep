import Foundation
import CoreGraphics
import IOKit
import IOKit.ps

/// 判定是否处于「原生 clamshell」场景：外接显示器 + 电源适配器同时满足。
/// 按用户决策：命中时 App 完全不干涉，合盖行为跟系统默认（保活）走。
enum DockState {
    static func isDocked(acPowered: Bool?, externalDisplay: Bool?) -> Bool? {
        if acPowered == false { return false }
        if externalDisplay == false { return false }
        guard acPowered == true, externalDisplay == true else { return nil }
        return true
    }

    static func isACPowered() -> Bool? {
        if let connected = adapterConnected() { return connected }
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let source = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() else { return nil }
        switch source as String {
        case kIOPMACPowerKey: return true
        case kIOPMBatteryPowerKey, kIOPMUPSPowerKey: return false
        default: return nil
        }
    }

    /// 适配器已连接时，即使电池暂停充电也视为接入电源。
    private static func adapterConnected() -> Bool? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let raw = IORegistryEntryCreateCFProperty(service, "ExternalConnected" as CFString, kCFAllocatorDefault, 0) else {
            return nil
        }
        return (raw.takeRetainedValue() as? NSNumber)?.boolValue
    }

    /// 任一非内建显示器在线即视为外接屏（AirPlay/Sidecar 虚拟屏也计入）
    static func hasExternalDisplay() -> Bool? {
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(displayIDs.count), &displayIDs, &count) == CGError.success else {
            return nil
        }
        for index in 0..<Int(count) where CGDisplayIsBuiltin(displayIDs[index]) == 0 {
            return true
        }
        return false
    }
}

/// 读取当前电源模式所用的空闲计时器。
enum SystemPowerSettings {
    struct Values: Equatable, Sendable {
        let systemSleepMinutes: Int?
        let displaySleepMinutes: Int?
    }

    static let unavailable = Values(systemSleepMinutes: nil, displaySleepMinutes: nil)

    static func read() -> Values {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["-g"]
        let pipe = Pipe()
        process.standardOutput = pipe
        do { try process.run() } catch { return unavailable }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else { return unavailable }
        return parse(text)
    }

    static func parse(_ text: String) -> Values {
        var systemSleep: Int?
        var displaySleep: Int?
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 2, let minutes = Int(parts[1]), minutes >= 0 else { continue }
            if parts[0] == "sleep" { systemSleep = minutes }
            if parts[0] == "displaysleep" { displaySleep = minutes }
        }
        return Values(systemSleepMinutes: systemSleep, displaySleepMinutes: displaySleep)
    }
}
