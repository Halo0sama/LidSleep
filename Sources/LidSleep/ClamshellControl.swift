import Foundation
import IOKit
import IOKit.pwr_mgt

/// 合盖睡眠总开关（xnu 用户客户端 selector 12 = kPMSetClamshellSleepState）。
///
/// 标量入参 1 = 禁用原生合盖睡眠，0 = 恢复。
/// 注意：AppleClamshellCausesSleep 属性为懒更新（仅在盖子/显示事件时重算），
/// 不能用该属性判断本开关是否生效。
enum ClamshellControl {
    /// true = 禁用原生合盖睡眠（接管）；false = 恢复原生行为
    static func setLidSleepDisabled(_ disabled: Bool) -> Bool {
        let connection = IOPMFindPowerManagement(kIOMainPortDefault)
        guard connection != 0 else { return false }
        defer { IOServiceClose(connection) }

        var input: UInt64 = disabled ? 1 : 0
        return IOConnectCallScalarMethod(connection, 12, &input, 1, nil, nil) == kIOReturnSuccess
    }
}
