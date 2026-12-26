import Foundation
import UserNotifications
import os

/// 系统通知：让「真睡了」「任务等待中」「请求失败」一眼可辨
enum SleepNotifier {
    private static let logger = Logger(subsystem: "com.halo.lidsleep", category: "notify")
    private static let delegate = NotificationDelegate()

    static func activate() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = delegate
        center.requestAuthorization(options: [.alert]) { granted, error in
            if let error {
                logger.error("通知授权失败：\(String(describing: error), privacy: .public)")
            } else {
                logger.info("通知授权：\(granted, privacy: .public)")
            }
        }
    }

    static func notify(title: String, body: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                logger.error("通知发送失败：\(String(describing: error), privacy: .public)")
            }
        }
    }
}

final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    /// 菜单栏应用常驻前台，需要显式声明横幅呈现
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }
}
