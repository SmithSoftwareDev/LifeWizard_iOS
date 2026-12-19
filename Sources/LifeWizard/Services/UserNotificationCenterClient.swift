#if canImport(UserNotifications)
import Foundation
@preconcurrency import UserNotifications

@MainActor
final class UserNotificationCenterClient: NSObject, LocalNotificationCenterClient {
    private let center: UNUserNotificationCenter

    override init() {
        center = UNUserNotificationCenter.current()
        super.init()
        center.delegate = self
    }

    func authorizationStatus() async -> NotificationAuthorization {
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined: return NotificationAuthorization.notDetermined
        case .denied: return NotificationAuthorization.denied
        case .authorized: return NotificationAuthorization.authorized
        case .provisional: return NotificationAuthorization.provisional
        case .ephemeral: return NotificationAuthorization.ephemeral
        @unknown default: return NotificationAuthorization.unsupported
        }
    }

    func requestAuthorization() async throws -> NotificationAuthorization {
        _ = try await center.requestAuthorization(options: [.alert, .badge, .sound])
        return await authorizationStatus()
    }

    func pendingRequestIdentifiers() async -> Set<String> {
        let requests = await center.pendingNotificationRequests()
        return Set(requests.map(\.identifier))
    }

    func pendingRequests() async -> [PlannedNotificationRequest] {
        await center.pendingNotificationRequests().compactMap { request in
            guard let trigger = request.trigger as? UNCalendarNotificationTrigger else { return nil }
            let components = trigger.dateComponents
            return PlannedNotificationRequest(
                identifier: request.identifier,
                title: request.content.title,
                body: request.content.body,
                trigger: .calendar(
                    NotificationCalendarComponents(
                        year: components.year,
                        month: components.month,
                        day: components.day,
                        weekday: components.weekday,
                        hour: components.hour,
                        minute: components.minute,
                        second: components.second,
                        timeZoneIdentifier: components.timeZone?.identifier
                    ),
                    repeats: trigger.repeats
                )
            )
        }
    }

    func add(_ request: PlannedNotificationRequest) async throws {
        let content = UNMutableNotificationContent()
        content.title = request.title
        content.body = request.body
        content.sound = .default
        let trigger: UNNotificationTrigger
        switch request.trigger {
        case let .calendar(components, repeats):
            var dateComponents = DateComponents()
            dateComponents.year = components.year
            dateComponents.month = components.month
            dateComponents.day = components.day
            dateComponents.weekday = components.weekday
            dateComponents.hour = components.hour
            dateComponents.minute = components.minute
            dateComponents.second = components.second
            dateComponents.timeZone = components.timeZoneIdentifier.flatMap(TimeZone.init(identifier:))
            trigger = UNCalendarNotificationTrigger(dateMatching: dateComponents, repeats: repeats)
        }
        try await center.add(UNNotificationRequest(identifier: request.identifier, content: content, trigger: trigger))
    }

    func removePendingRequests(withIdentifiers identifiers: [String]) {
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        // M4 intentionally has no task-specific routing payload. Opening a
        // notification opens the app, where current SwiftData state is read.
        completionHandler()
    }
}

extension UserNotificationCenterClient: @MainActor UNUserNotificationCenterDelegate {}
#else
@MainActor
final class UserNotificationCenterClient: LocalNotificationCenterClient {
    func authorizationStatus() async -> NotificationAuthorization { .unsupported }
    func requestAuthorization() async throws -> NotificationAuthorization { .unsupported }
    func pendingRequestIdentifiers() async -> Set<String> { [] }
    func pendingRequests() async -> [PlannedNotificationRequest] { [] }
    func add(_ request: PlannedNotificationRequest) async throws { }
    func removePendingRequests(withIdentifiers identifiers: [String]) { }
}
#endif
