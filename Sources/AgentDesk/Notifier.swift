import AppKit
import UserNotifications

/// 보고 있지 않은 세션이 끝나거나 승인을 기다릴 때 알린다.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()
    var onOpen: ((UUID) -> Void)?
    // 앱 번들로 실행하지 않으면(테스트 등) 알림 센터를 쓸 수 없다.
    private lazy var center: UNUserNotificationCenter? = {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        return center
    }()

    func start() { _ = center }
    func requestPermission() { if Preferences.notifies || Preferences.notifiesApproval { center?.requestAuthorization(options: [.alert, .sound]) { _, _ in } } }

    func post(_ title: String, body: String, session: UUID) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = Preferences.notificationSound ? .default : nil
        content.userInfo = ["session": session.uuidString]
        center?.add(UNNotificationRequest(identifier: session.uuidString, content: content, trigger: nil))
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        Preferences.notificationSound ? [.banner, .sound] : [.banner]
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let id = (response.notification.request.content.userInfo["session"] as? String).flatMap(UUID.init)
        await MainActor.run {
            NSApp.activate()
            if let id { onOpen?(id) }
        }
    }
}
