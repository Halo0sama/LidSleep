/// 一行代表一个应用。即使其中一条请求被过滤，其他有效请求仍能延迟睡眠。
struct AppImpact: Identifiable {
    enum Context { case active, unknown, system, keepAwake, requesting }

    let name: String
    let rule: AppRule
    let effects: [RequestEffect]
    let context: Context

    var id: String { name }
    var delaysSleep: Bool { context == .active && effects.contains(where: \.delaysSleep) }
    var temporaryOnly: Bool { delaysSleep && !effects.contains(.wait) }
    var priority: Int { delaysSleep ? 0 : effects.isEmpty ? 2 : 1 }

    var detail: String {
        if effects.isEmpty && context != .unknown { return "当前无请求 · 仅保存规则" }
        switch context {
        case .system: return "由系统管理 · 规则暂不生效"
        case .keepAwake: return "保持唤醒中 · 规则暂不生效"
        case .requesting: return "已在请求睡眠"
        case .unknown: return "暂时无法判断"
        case .active: break
        }

        if temporaryOnly { return "最多等 30 秒 · 临时系统活动" }
        if delaysSleep {
            if effects.count > 1 {
                let count = effects.filter(\.delaysSleep).count
                return "会等待 · \(effects.count) 项请求中 \(count) 项生效"
            }
            return rule == .wait ? "会等待 · 应用规则优先" : "会等待 · 有防休眠请求"
        }
        if effects.contains(.ignored) { return "不等待 · 已忽略此应用" }
        if effects.contains(.tasksOnly) { return "不等待 · 仅任务模式" }
        if effects.contains(.graceEnded) { return "不等待 · 临时等待已结束" }
        return "不等待 · 系统媒体控制"
    }
}
