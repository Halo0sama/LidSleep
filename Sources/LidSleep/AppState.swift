import Foundation

/// 全局共享状态（菜单栏 App 常驻，单一实例即可）
@MainActor
final class AppState {
    static let shared = AppState()

    let monitor = LidMonitor()

    private init() {}
}
