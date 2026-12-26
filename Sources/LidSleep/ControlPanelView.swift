import SwiftUI
import ServiceManagement

/// 菜单栏弹出面板：状态 + 设置（液态玻璃质感）
struct ControlPanelView: View {
    @Bindable private var monitor = AppState.shared.monitor
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var loginError: String?

    var body: some View {
        let rows = monitor.appRows
        VStack(alignment: .leading, spacing: 12) {
            // 标题行
            HStack(spacing: 10) {
                Image(systemName: "moon.zzz.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.tint)
                Text("LidSleep")
                    .font(.headline)
            }

            // 状态胶囊（系统面板已自带液态玻璃，内部不再叠加 glassEffect，
            // 否则在 MenuBarExtra 窗口内会渲染丢失——实测 macOS 27.2）
            HStack(spacing: 8) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(monitor.statusLine)
                    .font(.callout)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(.quinary, in: Capsule())

            if let detail = monitor.statusDetail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(Color.primary.opacity(0.74))
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let error = monitor.lastError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if let action = monitor.lastAction {
                Text("最近动作：\(action)")
                    .font(.caption)
                    .foregroundStyle(Color.primary.opacity(0.74))
            }

            if monitor.enabled {
                Picker("等待策略", selection: $monitor.policy) {
                    Text("智能").tag(SleepPolicy.smart)
                    Text("仅任务").tag(SleepPolicy.tasks)
                }.pickerStyle(.segmented)
                Text(monitor.policy == .tasks
                     ? "默认只等 Agent 和 caffeinate 的请求。其他应用可单独设为「始终等待」。"
                     : "默认等待防休眠请求，跳过系统媒体控制。临时活动最多等 30 秒。")
                    .font(.caption).foregroundStyle(Color.primary.opacity(0.74))
                    .fixedSize(horizontal: false, vertical: true)

                if !rows.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("应用对合盖睡眠的影响").fontWeight(.medium)
                            Spacer()
                            Text("应用规则").foregroundStyle(Color.primary.opacity(0.74))
                        }.font(.caption)
                        if rows.count > 3 {
                            ScrollView { appRows(rows) }
                                .frame(height: 156)
                        } else {
                            appRows(rows)
                        }
                        Divider()
                        Text(monitor.ruleHint)
                            .font(.caption)
                            .foregroundStyle(Color.primary.opacity(0.74))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12)
                    .background(.quinary, in: RoundedRectangle(cornerRadius: 12))
                }
            }

            Picker(selection: $monitor.keepAwakeMode) {
                Text("关闭").tag(KeepAwakeMode.off)
                Text("始终").tag(KeepAwakeMode.always)
                Text("仅使用电源适配器时").tag(KeepAwakeMode.powerAdapter)
            } label: {
                Label("保持唤醒", systemImage: "cup.and.saucer")
            }
            .pickerStyle(.menu)
            .help("阻止 Mac 空闲睡眠，显示器仍按系统设置关闭。")

            if monitor.keepAwakeMode == .powerAdapter && !monitor.isKeepingAwake {
                Text("接入电源适配器后自动开启")
                    .font(.caption2)
                    .foregroundStyle(Color.primary.opacity(0.74))
            }

            Toggle(isOn: $monitor.enabled) {
                Label("启用合盖即眠", systemImage: "power.circle")
            }
            .toggleStyle(.switch)

            // 持锁释放后的睡眠延迟
            Picker(selection: $monitor.delayMode) {
                Text("跟随显示器设置").tag(-1)
                Text("立即").tag(0)
                Text("1 分钟").tag(1)
                Text("5 分钟").tag(5)
                Text("15 分钟").tag(15)
                Text("30 分钟").tag(30)
            } label: {
                Label("等待结束后延迟", systemImage: "timer")
            }
            .pickerStyle(.menu)
            .disabled(!monitor.enabled)

            if monitor.enabled && monitor.delayMode == -1 {
                Text(systemDelayHint)
                    .font(.caption2)
                    .foregroundStyle(Color.primary.opacity(0.74))
            }

            // 主操作：醒目玻璃按钮
            Button {
                monitor.sleepManually()
            } label: {
                Label(monitor.isRequestingSleep ? "正在请求睡眠…" : "立即睡眠（测试）", systemImage: "powersleep")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .disabled(monitor.isRequestingSleep)

            Divider()

            Toggle("登录时自动启动", isOn: Binding(
                get: { loginStatus == .enabled || loginStatus == .requiresApproval },
                set: setLaunchAtLogin
            ))
                .toggleStyle(.switch)
            if loginStatus == .requiresApproval {
                Button("在系统设置中批准自动启动") { SMAppService.openSystemSettingsLoginItems() }
                    .font(.caption)
            } else if let loginError {
                Text(loginError)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            HStack {
                if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                    Text("v\(version)")
                        .font(.caption2)
                        .foregroundStyle(Color.primary.opacity(0.74))
                }
                Spacer()
                Button("退出") { NSApp.terminate(nil) }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.primary.opacity(0.74))
            }
        }
        .padding(16)
        .frame(width: 350)
        .onAppear {
            loginStatus = SMAppService.mainApp.status
            monitor.panelVisible = true
            monitor.refreshPanel()
        }
        .onDisappear {
            monitor.panelVisible = false
        }
    }

    // MARK: - 子视图

    private func appRows(_ rows: [AppImpact]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(rows) { row in
                if row.id != rows.first?.id { Divider() }
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.name)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                            .help(row.name)
                        Label(row.detail, systemImage: row.delaysSleep ? "clock" : "minus.circle")
                            .font(.caption)
                            .foregroundStyle(row.delaysSleep ? Color.orange : Color.primary.opacity(0.76))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    Picker("\(row.name) 的合盖规则", selection: Binding(
                        get: { row.rule },
                        set: { monitor.setRule($0, for: row.name) }
                    )) {
                        ForEach(AppRule.allCases, id: \.self) { rule in
                            Text(rule.rawValue).tag(rule)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .frame(width: 92)
                    .help("按策略使用上方设置。始终等待或忽略会覆盖策略，适用于该名称下的所有请求。")
                }
            }
        }
    }

    private var statusColor: Color {
        if monitor.lastError != nil { return .orange }
        if monitor.isKeepingAwake { return .blue }
        guard monitor.enabled else { return .gray }
        if monitor.lidClosed == nil || monitor.isDocked == nil { return .orange }
        if monitor.isDocked == true { return .blue }
        if monitor.willWait || monitor.isCountingDown || !monitor.assertionsAvailable { return .orange }
        return .green
    }

    private var systemDelayHint: String {
        let sleep = timerLabel(monitor.powerSettings.systemSleepMinutes)
        let display = timerLabel(monitor.powerSettings.displaySleepMinutes)
        return "系统空闲睡眠 \(sleep) · 显示器关闭 \(display)\n当前延迟 \(monitor.releaseDelayMinutes) 分钟"
    }

    private func timerLabel(_ minutes: Int?) -> String {
        guard let minutes else { return "未知" }
        return minutes == 0 ? "永不" : "\(minutes) 分钟"
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        let service = SMAppService.mainApp
        loginError = nil
        defer { loginStatus = service.status }
        do {
            if enabled { try service.register() } else { try service.unregister() }
        } catch {
            loginError = "无法更新登录启动设置。请在系统设置的登录项中检查 LidSleep。"
        }
    }
}
