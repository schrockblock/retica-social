import Foundation
import UserNotifications
import SocialNotify

/// Whether Apple has granted `com.apple.developer.usernotifications.filtering` to this extension.
/// Until it has (and the key is uncommented in ReticaSocialNotificationService.entitlements), empty
/// content does not hide a notification: iOS shows the hub's placeholder instead. So while this is
/// false a "no banner" decision shows "New activity", never a blank or the hub's text. Flip it in
/// the same change that uncomments the entitlement (docs/push-setup.md).
let filteringEntitlementGranted = false

/// Stashes a push's packets in the app-group inbox and decides its banner on this device
/// (`SocialPushHandler`, `NotifyJudge`). Links only SocialNotify: no TCA, no SQLite, no proofs.
///
/// `contentHandler` is called exactly once on every path: `finish` takes it under the lock and
/// clears it, so a late `serviceExtensionTimeWillExpire` (or a late normal finish) is a no-op.
/// Copied from Nbhd's `NbhdNotificationService`.
final class NotificationService: UNNotificationServiceExtension {
    private let lock = NSLock()
    private var contentHandler: ((UNNotificationContent) -> Void)?

    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        lock.withLock { self.contentHandler = contentHandler }
        // No app group: nowhere to stash, nothing to judge with. Say only that something came.
        guard let handler = SocialPushHandler.live() else {
            finish(NotifyJudge.fallback)
            return
        }
        let plan = handler.plan(userInfo: request.content.userInfo)
        finish(plan.decision)
    }

    override func serviceExtensionTimeWillExpire() {
        finish(NotifyJudge.fallback)
    }

    private func finish(_ decision: NotifyDecision) {
        let handler: ((UNNotificationContent) -> Void)? = lock.withLock {
            defer { contentHandler = nil }
            return contentHandler
        }
        handler?(Self.content(for: SocialPushHandler.shown(decision, filteringGranted: filteringEntitlementGranted)))
    }

    private static func content(for decision: NotifyDecision) -> UNNotificationContent {
        switch decision {
        case let .banner(title, body):
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            return content
        case .silent:
            // Hides the notification; reached only once filtering is granted.
            return UNNotificationContent()
        }
    }
}
